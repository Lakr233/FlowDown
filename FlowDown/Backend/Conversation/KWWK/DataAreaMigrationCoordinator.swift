import Combine
import Foundation
import os
import Storage

/// Outcome returned by Settings -> Data Control -> "Re-import from Previous iCloud".
struct DataAreaReimportOutcome: Equatable, Sendable {
    let deferred: Bool
    let result: MigrationRunResult

    /// Read to the end, the old iCloud history included, and nothing failed, was unreadable or waits for a download.
    var isEverythingMoved: Bool {
        !deferred && !result.stoppedEarly && result.legacyPullCompleted && !hasItemsLeft && result.damagedConversations == 0
    }

    /// Something failed, waits for a download or was left out. Not what is only damaged: "Migrate Data" does nothing for that.
    var hasItemsLeft: Bool {
        result.smallFilesFailed + result.smallFilesDeferredNotDownloaded > 0
            || result.conversationsFailed - result.damagedConversations + result.conversationsDeferredNotDownloaded > 0
            || !result.state.failedItems.isEmpty
            || result.state.legacyPullBlockedItems?.isEmpty == false
            || (result.state.legacyPullSkippedRecords ?? 0) > 0
    }
}

/// Keeps the old data: it may be a conversation of it that was moved, and nothing in the file says so any more.
struct UnreadableConversationFile: Error, Equatable {
    /// The name of its package, as Files shows it.
    let name: String
}

/// The old database stays: 5.x wrote to it since everything was erased, or it does not count as erased here.
struct OldDatabaseKept: Error {}

/// Outcome of advancing an unfinished read-only legacy CloudKit catch-up pull during a background processing task.
enum BackgroundLegacyPullOutcome: String, Equatable, Sendable {
    case notNeeded
    case skippedBusy
    case completed
    case deferred
    case stoppedEarly
}

/// Launch-time decision for presenting `MigrationFlow` (mutually exclusive with `WelcomeFlow`).
enum MigrationLaunchDecision: Equatable, Sendable {
    case pending
    case notNeeded
    case intro
    case resumeProgress
}

/// Live UI snapshot published on the main thread for `MigrationProgressPage`.
struct MigrationFlowSnapshot: Equatable, Sendable {
    var progress: MigrationProgress
    var smallFilesCompleted: Bool
    var conversationsCompleted: Bool
    var showsLegacyCloudStep: Bool
    var legacyCloudPullDeferred: Bool
    /// A part of the previous iCloud history was never read. Not so when that was only asked again, for single items that are left.
    var isHistoryUnread: Bool
    var legacyCloudPullCompleted: Bool
    /// The migration is over without the previous iCloud history: with sync off, or without iCloud, nobody asked for it.
    var isHistoryLeftOut: Bool
    var updatedConversationCount: Int
    var smallFileFailedCount: Int
    /// Of this device, or of which nobody knows from where they are.
    var conversationFailedCount: Int
    var totalFailedCount: Int
    var isReimportMode: Bool
    /// The migration goes on later: something of it is still to come, however this run ended.
    var isUnfinished: Bool
    /// Only because of files that iCloud has not downloaded yet.
    var isWaitingForDownload: Bool
    /// Conversations of this device's old data that are in this version now. Nil when that is not known.
    var deviceConversationCount: Int?
    /// Conversations this device did not have, from the previous iCloud history. Nil when that is not known.
    var addedConversationCount: Int?
    /// Conversations of the old data that were deleted in this version, and stay deleted.
    var deletedConversationCount: Int
    /// How many `deviceConversationCount` would be with everything moved. Nil when that is not known.
    var deviceConversationTotal: Int?
    /// The same for `addedConversationCount`, and how many of those could not be moved.
    var addedConversationTotal: Int?
    var addedConversationFailedCount: Int
    /// What is being moved came with the previous iCloud history; everything of this device was gone through before.
    var isMovingPulledHistory: Bool
    /// The conversations of this device are done for the page, also while `conversationsCompleted` waits for a download.
    var isDeviceGoneThrough: Bool
    /// The person was asked to continue in this launch, and never used this version before.
    var isFirstUpgrade: Bool
    /// A newer version of the app wrote the data area in use: nothing can be moved into it.
    var isAreaReadOnly: Bool
    /// The old database is damaged: what of it is lost.
    var oldDatabaseDamage: LegacyDatabaseDamage?

    init(
        progress: MigrationProgress = MigrationProgress(),
        smallFilesCompleted: Bool = false,
        conversationsCompleted: Bool = false,
        showsLegacyCloudStep: Bool = false,
        legacyCloudPullDeferred: Bool = false,
        isHistoryUnread: Bool = false,
        legacyCloudPullCompleted: Bool = false,
        isHistoryLeftOut: Bool = false,
        updatedConversationCount: Int = 0,
        smallFileFailedCount: Int = 0,
        conversationFailedCount: Int = 0,
        totalFailedCount: Int = 0,
        isReimportMode: Bool = false,
        isUnfinished: Bool = false,
        isWaitingForDownload: Bool = false,
        deviceConversationCount: Int? = nil,
        addedConversationCount: Int? = nil,
        deletedConversationCount: Int = 0,
        deviceConversationTotal: Int? = nil,
        addedConversationTotal: Int? = nil,
        addedConversationFailedCount: Int = 0,
        isMovingPulledHistory: Bool = false,
        isDeviceGoneThrough: Bool = false,
        isFirstUpgrade: Bool = false,
        isAreaReadOnly: Bool = false,
        oldDatabaseDamage: LegacyDatabaseDamage? = nil,
    ) {
        self.progress = progress
        self.smallFilesCompleted = smallFilesCompleted
        self.conversationsCompleted = conversationsCompleted
        self.showsLegacyCloudStep = showsLegacyCloudStep
        self.legacyCloudPullDeferred = legacyCloudPullDeferred
        self.isHistoryUnread = isHistoryUnread
        self.legacyCloudPullCompleted = legacyCloudPullCompleted
        self.isHistoryLeftOut = isHistoryLeftOut
        self.updatedConversationCount = updatedConversationCount
        self.smallFileFailedCount = smallFileFailedCount
        self.conversationFailedCount = conversationFailedCount
        self.totalFailedCount = totalFailedCount
        self.isReimportMode = isReimportMode
        self.isUnfinished = isUnfinished
        self.isWaitingForDownload = isWaitingForDownload
        self.deviceConversationCount = deviceConversationCount
        self.addedConversationCount = addedConversationCount
        self.deletedConversationCount = deletedConversationCount
        self.deviceConversationTotal = deviceConversationTotal
        self.addedConversationTotal = addedConversationTotal
        self.addedConversationFailedCount = addedConversationFailedCount
        self.isMovingPulledHistory = isMovingPulledHistory
        self.isDeviceGoneThrough = isDeviceGoneThrough
        self.isFirstUpgrade = isFirstUpgrade
        self.isAreaReadOnly = isAreaReadOnly
        self.oldDatabaseDamage = oldDatabaseDamage
    }
}

/// The one migration there is, for whoever shows it: from its start, by "Migrate Data" or by the app, until it is ended by
/// hand, with the account, with sync or with an erase. `uiSnapshot` says how far it is.
struct MigrationSession: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case running, finished, stopped }

    var phase: Phase
    /// The person started it with "Migrate Data".
    var isRequested: Bool
}

/// App-level coordinator for FlowDown 5.x -> 6.0 data-area migration (mapping sections 1, 2.1, 5;
/// Ato review question 4 items 1-5; Ato 5817 reminders 1-5).
///
/// Responsibilities:
/// 1. Launch sequencing:
///    - Phase 1 (small files: `Models/`, `MCP/`, `Templates/` + `SecretStore` + `LocalSecretFailures`) completes and
///      populates `ModelManager` / `MCPService` / `ChatTemplateManager` BEFORE revealing the conversation list.
///    - Conversation list opens immediately (deduplicated merge of indexed files + not-yet-migrated / failed legacy DB
///      conversations) while background CloudKit read-only pull + Phase 2 migrate conversations newest-to-oldest.
/// 2. Temporary read-only legacy database overlay retirement:
///    - Retires small-file legacy overlay once `smallFilesCompleted == true` for the active area.
///    - Retires normal conversation legacy overlay once `conversationsCompleted == true` for the active area, keeping
///      ONLY conversations currently in `failedItems` visible from read-only `Objects.db` (read-only fallback mode).
/// 3. Mid-migration on-demand conversion (`ensureConversationMigrated` / `ensureConversationMigratedOnQueue`) for open,
///    send, rename/favorite/icon edit, and tombstone cleanup on delete.
/// 4. Live Combine publishers for the conversation list's subtle top progress bar (`progress`) and ChatView / Settings
///    failed-item indicators (`failedItems`).
/// 5. Clean stop & resume across `DataAreaSwitchCoordinator` root switches and live iCloud account changes.
final class DataAreaMigrationCoordinator: @unchecked Sendable {
    static let shared = DataAreaMigrationCoordinator()

    /// Published on main thread for `ConversationSelectionView`'s subtle top progress bar.
    let progress = CurrentValueSubject<MigrationProgress, Never>(MigrationProgress())
    /// Published on main thread for `ChatView` read-only fallback banners and Settings -> Items Not Updated.
    let failedItems = CurrentValueSubject<[MigrationFailureRecord], Never>([])
    /// Published on main thread so `MainController` coordinates `MigrationFlow` vs `WelcomeFlow` without blocking main.
    let launchDecision = CurrentValueSubject<MigrationLaunchDecision, Never>(.notNeeded)
    /// Published on main thread for `MigrationProgressPage` live step rows, counts, and action bar state.
    let uiSnapshot = CurrentValueSubject<MigrationFlowSnapshot, Never>(MigrationFlowSnapshot())
    /// Sent on the main thread when something that ran has ended (`isMovingOldData`).
    let runEnded = PassthroughSubject<Void, Never>()

    private struct State {
        var isStarted = false
        var generation = 0
        var activeAreaIdentity: String?
        var activeAreaRootPath: String?
        var isAreaReadOnly = false
        var activeMigrationState: MigrationState?
        /// As it was when the data area was opened, for what is asked before the launch applies it.
        var openedMigrationState: MigrationState?
        var launchTask: Task<Void, Never>?
        var backgroundTask: Task<MigrationRunResult?, Never>?
        var backgroundLegacyCatchUpTask: Task<BackgroundLegacyPullOutcome, Never>?
        var isBackgroundLegacyCatchUpRunning = false
        var cloudPullerFactory: @Sendable () -> any LegacyCloudKitPulling = {
            LegacyCloudKitPuller(containerIdentifier: CloudKitConfig.containerIdentifier)
        }
        var configurationProvider: @Sendable () -> DataAreaMigrationOrchestrator.Configuration = {
            DataAreaMigrationOrchestrator.Configuration()
        }
        var legacyDatabaseExistsProvider: @Sendable () -> Bool = { AppEnvironment.current.legacyDatabase.hasLegacyDatabase }
        var beforeItemHook: (@Sendable (MigrationItemKey, Int) throws -> Void)?
        var itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)?
        var phase1DidCompleteObserver: (@Sendable (MigrationState) -> Void)?
        var pausePhase2Gate: CheckedContinuation<Void, Never>?
        var shouldPauseBeforePhase2 = false
        var waitingForFirstUpgradeConfirmation = false
        var firstUpgradeConfirmed = false
        var firstUpgradeConfirmationGate: CheckedContinuation<Void, Never>?
        var latestProgress = MigrationProgress()
        var showsLegacyCloudStep = false
        var legacyCloudPullDeferred = false
        /// True once the current run's legacy CloudKit pull finished successfully; its conversations and deletions are
        /// being (or have been) migrated by the same run.
        var legacyPullSucceededThisRun = false
        /// Whether everything of this device was gone through when that pull finished, so that only what it brought is left.
        var hadMovedDeviceAtPull = false
        /// The same, from before the pull until the run is over.
        var movesOnlyHistory = false
        var updatedConversationCount = 0
        /// Records of the previous iCloud history read so far, until all of it was read.
        var legacyRecordsRead = 0
        var isReimportMode = false
        /// That the old iCloud history was read already is noted, but could not be taken over.
        var holdsLegacyPull = false
        var clock = LegacyPullClock.shared
        var isCloudSyncSupported: @Sendable () -> Bool = { SyncSettings.isCloudSyncSupported }
        var session: MigrationSessionRecord?
        /// Where `session` is kept; nil until a data area is known.
        var sessionURL: URL?
        var sessionSavedAt = Date.distantPast
        /// The conversations opened, and moved with that, before the session of the launch began: it counts them, too.
        var movedBeforeSession: (area: String, ids: Set<String>)?
        /// "Migrate Data" was tapped while something ran without a session.
        var wantsSession = false
        /// Of a launch only one run counts towards going on without what iCloud cannot deliver.
        var countsIncompletePull = false
        var firstListingTimeout: TimeInterval = 30
        /// The last run left only what waits for a download: before that is here, another one would only read everything again.
        var waitsForDownload = false
        /// What of it was here when a run was last started for it: that does not start another one.
        var downloadedBefore: Set<String> = []
        /// Something wanted the session to go on while it ran.
        var resumesAfterRun = false
        /// From a tap or an event until its run is there.
        var isStarting = false
        var startTask: Task<Void, Never>?
        var launchingGeneration: Int?
        var lastRun = 0
        var activeRun: Int?
        /// How many records of the old iCloud history the unfinished pull had saved when it was last looked at.
        var savedRecords = 0
        var isInBackground = false
        var heatProvider: @Sendable () -> (heat: ProcessInfo.ThermalState, savesPower: Bool) = {
            (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled)
        }

        var isRunning: Bool {
            isStarting || launchingGeneration != nil || activeRun != nil || isBackgroundLegacyCatchUpRunning
        }

        func isCurrent(_ asked: Int?) -> Bool { asked == nil || asked == generation }

        func migrationState(for area: any DataArea) -> MigrationState? {
            [activeMigrationState, openedMigrationState].compactMap(\.self).first { $0.matchesAreaIdentity(area.identity) }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// From the start of the app until it is known that this is no first upgrade, or "Continue" was tapped.
    private let firstUpgradeHold = OSAllocatedUnfairLock(uncheckedState: (isHolding: false, waiting: [() -> Void]()))
    /// The changes of the lists, once something waited for a download.
    @MainActor private var listChanges: AnyCancellable?

    /// What is known about the old database, of its own lock: `legacyDB` asks for it from anywhere.
    private struct OldDatabaseKnowledge {
        /// Where `record` was read from; nil until then.
        var url: URL?
        var record: OldDatabaseRecord?
        /// Where one is that could not be read.
        var unreadableURL: URL?
        /// The last answer of `isOldDatabaseFinished`, for the lists, which ask often.
        var answer: (area: String, isSyncEnabled: Bool, isFinished: Bool)?
    }

    private let oldDatabaseKnowledge = OSAllocatedUnfairLock(initialState: OldDatabaseKnowledge())
    private static let noOldDatabase = LegacySQLiteReader(databaseDir: URL(fileURLWithPath: "/dev/null/Objects.db", isDirectory: true))

    private init() {}

    // MARK: The Old Database

    /// `database` for whoever wants to read it while `area` is in use: an empty one when nothing of it belongs there. The
    /// one place that decides this, for the lists, both parts of the migration and a conversation opened before it was moved.
    func oldDatabase(_ database: any LegacyDatabaseReading, for area: (any DataArea)?) -> any LegacyDatabaseReading {
        guard database.hasLegacyDatabase, isOldDatabaseFinished(for: area) else { return database }
        return Self.noOldDatabase
    }

    /// The same while the data area is being opened: all of it at the first launch after the update from 5.x, with nothing moved
    /// or erased yet. Later that is known only once the data area is open. Looks for the files, and reads none.
    func oldDatabaseWhileOpening(_ database: any LegacyDatabaseReading) -> any LegacyDatabaseReading {
        guard database.hasLegacyDatabase, let local = try? FDConvDataArea.directoriesProvider().local else { return Self.noOldDatabase }
        let isKnown = [MigrationStateStore.fileName, OldDatabaseRecordStore.fileName].contains {
            FileManager.default.fileExists(atPath: local.appendingPathComponent($0).path)
        }
        return isKnown ? Self.noOldDatabase : database
    }

    /// Whether the old database has the conversation, but nothing of it belongs into `area` (`isOldDatabaseFinished`): it was
    /// erased, or it is another account's. It is not made there then, neither from its rows nor empty.
    func isLeftInOldDatabase(_ id: Conversation.ID, for area: any DataArea) -> Bool {
        let database = AppEnvironment.current.legacyDatabase
        // Opening the old database reads all of it: not for a new conversation.
        guard database.hasLegacyDatabase, isOldDatabaseFinished(for: area), !ConversationManager.shared.files.isMadeHere(id) else { return false }
        return (try? database.legacyConversationSnapshot(identifier: id)) != nil
    }

    /// Whether the old database counts as moved while `area` is in use, whatever `migration.json` says: everything was
    /// erased, or it is the data of an iCloud account other than the one in use.
    func isOldDatabaseFinished(for area: (any DataArea)?) -> Bool {
        let isSyncEnabled = SyncSettings.isSyncEnabled
        let answer = oldDatabaseKnowledge.withLock { $0.answer }
        if let area, let answer, answer.area == area.identity, answer.isSyncEnabled == isSyncEnabled { return answer.isFinished }
        let record: OldDatabaseRecord
        do {
            guard let found = try oldDatabaseRecord(for: area) else { return false }
            record = found
        } catch {
            // It may say that nothing may be moved.
            Logger.app.errorFile("[Migration] what is known about the old database cannot be read, it is left alone: \(error.logCode)")
            return true
        }
        let isFinished = record.isErased == true || isOldDatabaseOfAnother(record, for: area, isSyncEnabled: isSyncEnabled)
        if let area {
            oldDatabaseKnowledge.withLock { known in
                guard known.record == record else { return }
                known.answer = (area: area.identity, isSyncEnabled: isSyncEnabled, isFinished: isFinished)
            }
        }
        return isFinished
    }

    /// Whether it is the data of an iCloud account other than the one in use.
    private func isOldDatabaseOfAnother(_ record: OldDatabaseRecord, for area: (any DataArea)?, isSyncEnabled: Bool) -> Bool {
        guard record.ownerIdentity != nil else { return false }
        if let area, area.kind == .iCloud { return !record.isOwned(byArea: area.identity, token: accountToken(of: area)) }
        // This device has the data of the account it is signed in to when sync was turned off, and otherwise only what was made
        // while no account was there.
        return isSyncEnabled || !record.isOwned(byArea: nil, token: FDConvDataArea.accountToken)
    }

    /// The old database as it is now, and when it was last written to before everything was erased. Nil unless 5.x wrote to it
    /// since: something in it may be nowhere else then. It still counts as erased, and nothing of it is moved, or what was erased
    /// would come back with it. The questions count what is new in it, and then it may be deleted. Off the main thread.
    func oldDatabaseWrittenSinceErase(for area: any DataArea) -> (now: OldDatabaseFingerprint, erasedMs: Int64)? {
        guard let record = try? OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area)), record.isErased == true,
              let erased = record.moved, !isOldDatabaseOfAnother(record, for: area, isSyncEnabled: SyncSettings.isSyncEnabled),
              let now = OldDatabaseFingerprint(databaseAt: AppEnvironment.current.legacyDatabase.databaseLocation), now != erased
        else { return nil }
        return (now, erased.writtenMs)
    }

    /// The iCloud account may be another one, or none, with the same data area still in use.
    func accountMayHaveChanged() async {
        oldDatabaseKnowledge.withLock { $0.answer = nil }
        // The data on this device stays in use, but a session there reads the history of the account signed in.
        guard let area = currentActiveArea(), area.kind == .local, let ended = endSession(unlessIn: area), !ended.isFinished else { return }
        let task = state.withLock { $0.backgroundTask }
        task?.cancel()
        _ = await task?.value
        guard ended.isRequested, !SyncSettings.isSyncEnabled else { return }
        // With sync off only the person reads a history: the next launch must not go on with that of another account.
        let stateURL = MigrationStateStore.fileURL(for: area)
        if let updated = try? await DataAreaQueue.shared.perform({ try MigrationStateStore.update(at: stateURL) { $0.pendingLegacyCloudPull = false } }) {
            applyStateSnapshot(updated, for: area)
        }
    }

    private func accountToken(of area: any DataArea) -> Data? {
        guard let opened = FDConvDataArea.activeResult, opened.area.identity == area.identity else { return nil }
        return opened.state.ubiquityIdentityToken
    }

    /// The old database to move into `area`. The first iCloud data area it goes into is its owner from then on, from before
    /// the first item is there: what is not moved yet when the account changes waits for this one.
    private func oldDatabase(_ database: any LegacyDatabaseReading, movingInto area: any DataArea) -> any LegacyDatabaseReading {
        let database = oldDatabase(database, for: area)
        guard area.kind == .iCloud, database.hasLegacyDatabase, !area.access.isReadOnly else { return database }
        let token = accountToken(of: area)
        let record = (try? oldDatabaseRecord(for: area)) ?? nil
        let isKnown = record?.ownerIdentity == area.identity && (token == nil || record?.ownerToken == token)
        guard !isKnown else { return database }
        do {
            try updateOldDatabaseRecord(for: area) { record in
                record.ownerIdentity = area.identity
                record.ownerToken = token
            }
        } catch {
            // `migration.json` names the data area, too.
            Logger.app.errorFile("[Migration] cannot record whose the old database is: \(error.logCode)")
        }
        return database
    }

    /// Reads what is known about the old database and what of it was moved before anybody can ask for it with `area` in use:
    /// on the main thread nothing is read.
    func willOpen(_ area: any DataArea) {
        _ = try? oldDatabaseRecord(for: area)
        let migrationState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        state.withLock { $0.openedMigrationState = migrationState }
    }

    /// The record for `area`, as it was read last; without an area, the one read last. On the main thread nothing is read:
    /// opening a data area did that (`willOpen`).
    private func oldDatabaseRecord(for area: (any DataArea)?) throws -> OldDatabaseRecord? {
        let url = area.map { OldDatabaseRecordStore.fileURL(for: $0) }
        let known = oldDatabaseKnowledge.withLock { $0 }
        guard let url, url != known.url, !Thread.isMainThread else {
            if let url, url == known.unreadableURL { throw CocoaError(.fileReadUnknown) }
            return url == nil || url == known.url ? known.record : nil
        }
        var record: OldDatabaseRecord?
        do {
            record = try OldDatabaseRecordStore.read(from: url)
        } catch {
            oldDatabaseKnowledge.withLock { $0 = OldDatabaseKnowledge(unreadableURL: url) }
            throw error
        }
        if record == nil, let area, AppEnvironment.current.legacyDatabase.hasLegacyDatabase,
           let found = OldDatabaseRecord(movedWithoutRecord: MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)))
        {
            // Kept now: `migration.json` names another data area once one is in use.
            record = (try? OldDatabaseRecordStore.update(at: url) { $0 = found }) ?? found
        }
        oldDatabaseKnowledge.withLock { $0 = OldDatabaseKnowledge(url: url, record: record) }
        return record
    }

    private func updateOldDatabaseRecord(for area: any DataArea, _ mutate: (inout OldDatabaseRecord) -> Void) throws {
        let url = OldDatabaseRecordStore.fileURL(for: area)
        let record = try OldDatabaseRecordStore.update(at: url, mutate)
        oldDatabaseKnowledge.withLock { $0 = OldDatabaseKnowledge(url: url, record: record) }
    }

    /// The old database whose items `DataMaintenance.eraseAllData()` marks as deleted in `area`. After an erase there that was
    /// closed halfway it counts as finished, but not everything in it may have its deletion marker yet.
    func oldDatabaseToErase(for area: (any DataArea)?) -> any LegacyDatabaseReading {
        let database = AppEnvironment.current.legacyDatabase
        guard let area, database.hasLegacyDatabase, let record = try? oldDatabaseRecord(for: area),
              record.isErased == true, record.erasedArea == area.identity
        else { return legacyDB }
        return database
    }

    /// Whether "Erase All Data" in `area` deletes the old database, too: not the one of another account, nor one that was erased in
    /// another data area. Before one is open nobody knows, and the question says that it goes.
    func isOldDatabaseErasedToo(for area: (any DataArea)?) -> Bool {
        guard AppEnvironment.current.legacyDatabase.hasLegacyDatabase else { return false }
        guard let area else { return true }
        let record = try? oldDatabaseRecord(for: area)
        return record?.isErased == true ? record?.erasedArea == area.identity : !isOldDatabaseFinished(for: area)
    }

    /// Whether the old database was moved into the iCloud Drive of an account and still counts. While nobody is signed in, nothing
    /// tells whether all of it arrived there, and none of it is in the list: "Delete Old Data" leaves it alone until then. One that
    /// was erased, and nothing was written to since, may go. Reads the dates of that one only.
    var isOldDatabaseOfAccount: Bool {
        guard let record = oldDatabaseKnowledge.withLock({ $0.record }), record.ownerIdentity != nil else { return false }
        guard record.isErased == true else { return true }
        // Erased by a version that did not note them, nobody knows.
        guard let erased = record.moved else { return false }
        return OldDatabaseFingerprint(databaseAt: AppEnvironment.current.legacyDatabase.databaseLocation) != erased
    }

    /// Whether the old database was moved into the iCloud Drive of an account, and nothing says that it is the one signed in now:
    /// "Delete Old Data" leaves it on this device for that one. Without iCloud Drive nobody can tell. Signed out,
    /// `isOldDatabaseOfAccount` decides.
    var isOldDatabaseOfAnotherAccount: Bool {
        let area = FDConvDataArea.activeArea
        guard let record = (try? oldDatabaseRecord(for: area)) ?? nil, record.ownerIdentity != nil else { return false }
        return !record.isOwned(byArea: area?.kind == .iCloud ? area?.identity : nil, token: FDConvDataArea.accountToken)
    }

    /// Whether everything was erased while there was an old database, also when that is gone.
    var wasOldDatabaseErased: Bool { oldDatabaseKnowledge.withLock { $0.record?.isErased == true } }

    /// The last thing an erase deletes. `asked` is the database as it was at the tap, and `identity` the data area then: the one of
    /// an account can have another identity later.
    func deleteErasedOldDatabaseOnQueue(_ asked: OldDatabaseFingerprint, for area: any DataArea, askedIn identity: String) throws {
        let database = AppEnvironment.current.legacyDatabase, manager = FileManager.default
        guard manager.fileExists(atPath: database.databaseDir.path) else { return }
        let record = try OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area))
        guard record?.isErased == true, let erasedArea = record?.erasedArea, [area.identity, identity].contains(erasedArea) else { throw OldDatabaseKept() }
        // First the file that is compared: when the app is closed before the rest is gone, the rest is worth nothing.
        if manager.fileExists(atPath: database.databaseLocation.path) {
            guard OldDatabaseFingerprint(databaseAt: database.databaseLocation) == asked else { throw OldDatabaseKept() }
            database.close()
            try manager.removeItem(at: database.databaseLocation)
        }
        AppEnvironment.lookAgainForLegacyDatabase()
        try manager.removeItem(at: database.databaseDir)
        Logger.app.infoFile("[Erase] the old database is deleted")
    }

    /// `DataMaintenance.eraseAllData()` erased everything: what the old database still holds comes back nowhere, although
    /// only the deletion markers of an iCloud data area say what was deleted. The same goes for the old iCloud history, also
    /// without a database, or with the one of another account: `token` or else `user` (`oldICloudUser`) is the account that was
    /// signed in when the person asked for it. `asked` is the database as it was then: what 5.x wrote since was not erased, and
    /// "Delete Old Data" must not take it for that. Returns what takes that back.
    func markOldDatabaseErasedOnQueue(
        for area: any DataArea, token: Data?, user: String? = nil, asked: OldDatabaseFingerprint? = nil,
    ) throws -> () -> Void {
        // One that cannot be read counts as finished, and once it can be read what is erased would come back.
        _ = try oldDatabaseRecord(for: area)
        let database = AppEnvironment.current.legacyDatabase
        let isDatabaseErased = database.hasLegacyDatabase && !isOldDatabaseFinished(for: area)
        let fingerprint = isDatabaseErased ? asked ?? OldDatabaseFingerprint(databaseAt: database.databaseLocation) : nil
        var found = OldDatabaseRecord()
        try updateOldDatabaseRecord(for: area) { record in
            found = record
            record.noteErasedHistory(token: token, user: user)
            guard isDatabaseErased else { return }
            record.isErased = true
            record.erasedArea = area.identity
            record.moved = fingerprint
        }
        let previous = found
        return { [self] in
            do {
                try updateOldDatabaseRecord(for: area) { $0 = previous }
            } catch {
                Logger.app.errorFile("[Migration] nothing was erased, but the old database still counts as erased: \(error.logCode)")
            }
        }
    }

    /// The person has what was erased read again: from now on the old iCloud history is not deleted unread.
    private func forgetErasedHistory(for area: any DataArea) throws {
        guard let record = try oldDatabaseRecord(for: area), record.isErased == true || record.erasedHistories != nil else { return }
        let token = FDConvDataArea.accountToken
        try updateOldDatabaseRecord(for: area) { $0.forgetErasedHistory(area: area.identity, token: token) }
    }

    /// Whether everything was erased while the iCloud account signed in now was: what other devices added to its old history since is
    /// not read any more, not even before "Delete Old Data" deletes it. Nil when it cannot be told now which account that is.
    func isOldHistoryErased() async -> Bool? {
        let found = await Task.detached(priority: .userInitiated) { () -> (record: OldDatabaseRecord, area: any DataArea)? in
            guard let area = FDConvDataArea.activeArea,
                  let record = try? OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area)) else { return nil }
            return (record, area)
        }.value
        guard let (record, area) = found else { return false }
        let token = FDConvDataArea.accountToken
        if record.isHistoryErased(area: area.identity, token: token) { return true }
        // Also with a token: it may have been erased while iCloud Drive was off.
        let erased = record.erasedUsers(token: token, known: currentState?.completedLegacyPullAccounts ?? [])
        guard !erased.isEmpty, isCloudSyncSupported() else { return false }
        let puller = state.withLock { $0.cloudPullerFactory() }
        return await puller.account(timeout: 5).map { erased.contains($0) }
    }

    /// The CloudKit user signed in, for an account that gives no identity token: iCloud Drive is off, while CloudKit still works.
    /// Nil with a token, and when nobody is signed in or it cannot be told now.
    func oldICloudUser() async -> String? {
        guard FDConvDataArea.accountToken == nil, isCloudSyncSupported() else { return nil }
        let puller = state.withLock { $0.cloudPullerFactory() }
        return await puller.account(timeout: 5)
    }

    /// Whose old iCloud data it is.
    func oldICloudAccount() async -> Data? {
        if let token = FDConvDataArea.accountToken { return token }
        return await oldICloudUser().map { Data($0.utf8) }
    }

    /// Whether 5.x may have written to the old database since its models, servers and templates, and since its conversations
    /// were last moved into `area`. The completed flags of `migration.json` do not say.
    private func oldDatabaseChanges(for area: any DataArea) -> (smallFiles: Bool, conversations: Bool) {
        let database = oldDatabase(AppEnvironment.current.legacyDatabase, for: area)
        guard let fingerprint = OldDatabaseFingerprint(databaseAt: database.databaseLocation) else { return (false, false) }
        let record = (try? OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area))) ?? nil
        return (record?.readSmallFiles != fingerprint, record?.readConversations != fingerprint)
    }

    /// Starts the new `migration.json` after a reset that deleted the iCloud data with what that reset left for it.
    private func adoptPulledHistories(for area: any DataArea) {
        let url = OldDatabaseRecordStore.fileURL(for: area)
        state.withLock { $0.holdsLegacyPull = false }
        do {
            guard let histories = try OldDatabaseRecordStore.read(from: url)?.pulledHistories else { return }
            try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { state in
                state.legacyPullCompletions = (state.legacyPullCompletions ?? [:]).merging(histories, uniquingKeysWith: max)
            }
            try updateOldDatabaseRecord(for: area) { $0.pulledHistories = nil }
        } catch {
            // It would bring back what was deleted. The next launch tries this again.
            state.withLock { $0.holdsLegacyPull = true }
            Logger.app.errorFile("[Migration] cannot take over that the old iCloud history was read, it is not read now: \(error.logCode)")
        }
    }

    // MARK: Injectable Hooks (Tests)

    var cloudPullerFactory: @Sendable () -> any LegacyCloudKitPulling {
        get { state.withLock { $0.cloudPullerFactory } }
        set { state.withLock { $0.cloudPullerFactory = newValue } }
    }

    var configurationProvider: @Sendable () -> DataAreaMigrationOrchestrator.Configuration {
        get { state.withLock { $0.configurationProvider } }
        set { state.withLock { $0.configurationProvider = newValue } }
    }

    /// The simulator has no iCloud.
    var isCloudSyncSupported: @Sendable () -> Bool {
        get { state.withLock { $0.isCloudSyncSupported } }
        set { state.withLock { $0.isCloudSyncSupported = newValue } }
    }

    var legacyDatabaseExistsProvider: @Sendable () -> Bool {
        get { state.withLock { $0.legacyDatabaseExistsProvider } }
        set { state.withLock { $0.legacyDatabaseExistsProvider = newValue } }
    }

    var beforeItemHook: (@Sendable (MigrationItemKey, Int) throws -> Void)? {
        get { state.withLock { $0.beforeItemHook } }
        set { state.withLock { $0.beforeItemHook = newValue } }
    }

    var itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)? {
        get { state.withLock { $0.itemFailureHook } }
        set { state.withLock { $0.itemFailureHook = newValue } }
    }

    var heatProvider: @Sendable () -> (heat: ProcessInfo.ThermalState, savesPower: Bool) {
        get { state.withLock { $0.heatProvider } }
        set { state.withLock { $0.heatProvider = newValue } }
    }

    var phase1DidCompleteObserver: (@Sendable (MigrationState) -> Void)? {
        get { state.withLock { $0.phase1DidCompleteObserver } }
        set { state.withLock { $0.phase1DidCompleteObserver = newValue } }
    }

    /// Test helper: when true, launch pauses right after Phase 1 + list reveal and before starting Phase 2 so tests
    /// can deterministically exercise mid-migration user actions (open, send, edit, delete) on unmigrated conversations.
    var pausesBeforePhase2ForTesting: Bool {
        get { state.withLock { $0.shouldPauseBeforePhase2 } }
        set { state.withLock { $0.shouldPauseBeforePhase2 = newValue } }
    }

    func resumePausedPhase2ForTesting() {
        let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.shouldPauseBeforePhase2 = false
            defer { s.pausePhase2Gate = nil }
            return s.pausePhase2Gate
        }
        cont?.resume()
    }

    // MARK: Overlay Retirement & Failed-Item Queries

    /// Whether `ModelManager`, `MCPService`, and `ChatTemplateManager` should overlay legacy read-only rows.
    /// Retires (`false`) once Phase 1 (`smallFilesCompleted`) completes for `area` (Ato 5817 item 2).
    func shouldOverlayLegacySmallFiles(for area: (any DataArea)?) -> Bool {
        guard let area else { return true }
        return state.withLock { s in
            guard let migrationState = s.migrationState(for: area) else { return true }
            return !migrationState.smallFilesCompleted
        }
    }

    /// Whether `ConversationManager` should overlay normal legacy read-only conversation rows.
    /// Retires (`false`) once Phase 2 (`conversationsCompleted`) completes for `area` (Ato 5817 item 2).
    func shouldOverlayLegacyConversations(for area: (any DataArea)?) -> Bool {
        guard let area else { return true }
        return state.withLock { s in
            guard let migrationState = s.migrationState(for: area) else { return true }
            return !migrationState.conversationsCompleted
        }
    }

    /// The old conversations that had been moved into `area` when it was opened, with the date of what was moved, by lowercased
    /// id. Not those moved since: their packages may not be listed yet. Nor those that failed since.
    func conversationsMovedBeforeOpening(_ area: any DataArea) -> [String: Int64] {
        let moved = state.withLock { $0.openedMigrationState?.completedConversations(inArea: area.identity) ?? [:] }
        guard !moved.isEmpty else { return [:] }
        let failed = failedConversationIds(for: area)
        return failed.isEmpty ? moved : moved.filter { !failed.contains($0.key) }
    }

    /// Before `area` is left because sync is switched: the old conversations that were moved into it and deleted there since,
    /// with no marker that says so. `notDownloaded` are the short ids of the packages only iCloud has. A package that is not
    /// downloaded and was renamed may be any of them, unless `index` knows it from before: its download is waited for.
    /// None while "Migrate Data" is to bring back what is gone and has not looked for it yet.
    func conversationsDeletedSinceMoved(
        in area: any DataArea, notDownloaded: Set<String>, index: ConversationIndex?, downloadWait: TimeInterval = 5,
    ) -> [String: Int64] {
        let isToBringBack = state.withLock {
            $0.session.map { $0.isRequested && !$0.isFinished && $0.lookedForLostConversations != true } ?? false
        }
        guard !isToBringBack else { return [:] }
        let moved = movedConversations(in: area)
        var unknown: [URL] = []
        let missing = FDConvStore.idsWithoutPackage(Set(moved.keys), root: area.conversationsURL) { package in
            let path = FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL)
            if let row = path.flatMap({ (try? index?.entry(packagePath: $0)) ?? nil }), row.problem == nil, !row.isPlaceholderId { return row.id }
            unknown.append(package)
            return ""
        }
        var deleted = moved.filter { missing?.contains($0.key) == true && !notDownloaded.contains(ConversationPackage.shortId($0.key)) }
        guard !deleted.isEmpty, !unknown.isEmpty else { return deleted }
        unknown.forEach { try? area.startDownloading($0) }
        let deadline = Date().addingTimeInterval(downloadWait)
        while unknown.contains(where: { FDConvStore.packageStatus(of: $0) == .notDownloaded }), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        for package in unknown {
            guard FDConvStore.packageStatus(of: package) == .downloaded, let id = FDConvStore.conversationId(ofPackage: package) else {
                Logger.app.infoFile("[Migration] it is not known whose renamed package is not downloaded; none of \(deleted.count) conversations counts as deleted")
                return [:]
            }
            deleted[id] = nil
        }
        return deleted
    }

    /// Whether one of those may be missing, before iCloud has listed its packages.
    func mayHaveDeletedSinceMoved(in area: any DataArea) -> Bool {
        FDConvStore.idsWithoutPackage(Set(movedConversations(in: area).keys), root: area.conversationsURL) { _ in "" }?.isEmpty == false
    }

    private func movedConversations(in area: any DataArea) -> [String: Int64] {
        MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).completedConversations(inArea: area.identity)
    }

    /// They count as moved into the data area on this device, too, where the migration would make them again. Called before that
    /// one is opened, and changes nothing for `area`: when the app is closed now, `area` stays in use.
    func leaveOut(_ deleted: [String: Int64], whenLeaving area: any DataArea) {
        guard !deleted.isEmpty else { return }
        do {
            try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { state in
                if state.matchesAreaIdentity(LocalDataArea.identity) {
                    state.completedConversations.merge(deleted, uniquingKeysWith: max)
                } else {
                    state.completedConversationsByArea = (state.completedConversationsByArea ?? [:]).merging([LocalDataArea.identity: deleted]) { $1 }
                }
            }
        } catch {
            Logger.app.errorFile("[Migration] \(deleted.count) deleted conversations may be made again: \(error.logCode)")
        }
    }

    /// Lowercased ids of conversations currently listed in `failedItems` for `area`.
    func failedConversationIds(for area: (any DataArea)?) -> Set<String> {
        guard let area else { return [] }
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(area.identity)
            else { return [] }
            return migrationState.failedConversationIds
        }
    }

    /// Whether `identifier` is currently a failed-migration conversation that must open in read-only fallback mode.
    func isFailedConversation(_ identifier: Conversation.ID, for area: (any DataArea)? = nil) -> Bool {
        let resolvedArea = area ?? currentActiveArea()
        guard let resolvedArea else { return false }
        let key = MigrationState.failureKey(kind: .conversation, id: identifier)
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(resolvedArea.identity)
            else { return false }
            return migrationState.failedItems[key] != nil
        }
    }

    /// Current cached migration state snapshot (primarily for diagnostics and tests).
    var currentState: MigrationState? {
        state.withLock { $0.activeMigrationState }
    }

    /// Cached migration state together with the identity of the data area it was loaded for.
    var currentStateAndAreaIdentity: (state: MigrationState?, areaIdentity: String?) {
        state.withLock { ($0.activeMigrationState, $0.activeAreaIdentity) }
    }

    /// True once `startAtLaunch()` or an explicit migration action has initialized the coordinator.
    var hasStarted: Bool {
        state.withLock { $0.isStarted }
    }

    /// Pure launch trigger matrix for `MigrationFlow`:
    /// - Clean install (no legacy `Objects.db`), read-only area, or everything migrated -> `.notNeeded`.
    /// - First-time upgrade, nothing migrated yet -> `.intro` (Page 1).
    /// - Interrupted upgrade -> `.resumeProgress` (Page 2 directly).
    /// `state` may be about another data area, for example when iCloud was turned on while the app was closed. That was no first
    /// upgrade either: what is there goes into the one in use without asking again. `hasLegacyDatabase` is false when the
    /// old database does not belong into it (`isOldDatabaseFinished`).
    static func evaluateLaunchDecision(
        hasLegacyDatabase: Bool,
        isAreaReadOnly: Bool,
        state: MigrationState,
    ) -> MigrationLaunchDecision {
        guard hasLegacyDatabase, !isAreaReadOnly else {
            return .notNeeded
        }
        // A migration names its data area before it moves anything.
        guard state.targetAreaIdentity != nil else { return .intro }
        return state.smallFilesCompleted && state.conversationsCompleted ? .notNeeded : .resumeProgress
    }

    /// Whether `state` shows conversations already migrated for `areaIdentity` while the previous (5.x) iCloud history
    /// has not been pulled and merged yet: a deferred or never-finished legacy CloudKit pull. Launch then runs the
    /// read-only pull, from where the last one stopped, and migrates the conversations and deletions it brings into the
    /// data area. The merge is idempotent (packages merge by record id, deletion markers always win, `Objects.db` and
    /// CloudKit stay untouched). Once a pull was merged (`legacyPullCompletedOnce`) it is never due again.
    static func needsLegacyHistoryCatchUp(state: MigrationState, areaIdentity: String, syncEnabled: Bool) -> Bool {
        guard state.matchesAreaIdentity(areaIdentity), state.conversationsCompleted,
              !state.isLegacyPullWaitingForPerson()
        else { return false }
        if state.legacyPullBlockedItems?.isEmpty == false {
            return true
        }
        guard !state.legacyPullCompletedOnce else { return false }
        return state.pendingLegacyCloudPull || syncEnabled
    }

    /// True while launch is paused at Page 1 (`MigrationIntroPage`) waiting for the user to tap "Continue".
    var isAwaitingFirstUpgradeConfirmation: Bool {
        state.withLock { $0.waitingForFirstUpgradeConfirmation }
    }

    /// Whether a migration runs, or may be about to: the launch has not looked yet, or waits for "Continue". On the main thread.
    var isMovingOldData: Bool {
        launchDecision.value == .pending || state.withLock { $0.waitingForFirstUpgradeConfirmation || $0.isRunning }
    }

    /// Opens the first-upgrade gate: the person tapped "Continue" on `MigrationIntroPage`, or "Migrate Data" before it was shown.
    func confirmFirstUpgradeMigration() {
        let (cont, shouldPublishStarting, currentFailed) = state.withLock { s -> (CheckedContinuation<Void, Never>?, Bool, Int) in
            s.firstUpgradeConfirmed = true
            s.waitingForFirstUpgradeConfirmation = false
            let gate = s.firstUpgradeConfirmationGate
            s.firstUpgradeConfirmationGate = nil
            // Never regress an already in-flight or completed migration back to `.smallFiles`
            // (for example when a background launch finished migrating before the user tapped Continue).
            let shouldStart = gate != nil || s.latestProgress.phase == .idle
            return (gate, shouldStart, s.activeMigrationState?.failedItems.count ?? 0)
        }
        if shouldPublishStarting {
            publishProgress(MigrationProgress(phase: .smallFiles, completed: 0, total: 0, failedCount: currentFailed))
        }
        // The page is not shown again, also not in a new window.
        letOldDataMove(.notNeeded)
        cont?.resume()
    }

    /// Whether nothing of 5.x may be moved yet, not even a conversation that is opened: a first upgrade waits for "Continue",
    /// and until the launch has looked nobody knows whether this is one.
    var holdsOldData: Bool { firstUpgradeHold.withLock { $0.isHolding } }

    /// Runs `work` on the main thread once old data may be moved, at once when it may be by now.
    func whenOldDataMayMove(_ work: @escaping () -> Void) {
        assert(Thread.isMainThread)
        let waits = firstUpgradeHold.withLockUnchecked { hold -> Bool in
            if hold.isHolding { hold.waiting.append(work) }
            return hold.isHolding
        }
        if !waits { work() }
    }

    /// `decision`: what a window that opens from now on shows.
    private func letOldDataMove(_ decision: MigrationLaunchDecision, in generation: Int? = nil) {
        guard state.withLock({ $0.isCurrent(generation) }) else { return }
        let waiting = firstUpgradeHold.withLockUnchecked { hold -> [() -> Void]? in
            guard hold.isHolding else { return nil }
            defer { hold = (false, []) }
            return hold.waiting
        }
        guard let waiting else { return }
        publishLaunchDecision(decision, in: generation)
        nonisolated(unsafe) let works = waiting
        DispatchQueue.main.async { for work in works { work() } }
    }

    /// Immediately updates the UI snapshot into updating state before Settings opens `MigrationFlow(.reimport)`
    /// so Page 2 never flashes a stale `.completed` state while awaiting the serialized coordinator gate.
    func prepareForReimport() {
        state.withLock { s in
            let currentFailed = s.activeMigrationState?.failedItems.count ?? 0
            s.isReimportMode = true
            s.showsLegacyCloudStep = true
            s.legacyCloudPullDeferred = false
            s.legacyPullSucceededThisRun = false
            s.updatedConversationCount = 0
            s.latestProgress = MigrationProgress(phase: .smallFiles, completed: 0, total: 0, failedCount: currentFailed)
            publishLocked(s)
        }
    }

    /// Immediately transitions the UI snapshot into active updating state when the user taps retry in `MigrationFlow`.
    /// A session goes on as what it is, and one that runs is left as it is.
    func prepareForRetry(isReimport: Bool) {
        let (isRunning, session, isPutOff, isDeviceMoved) = state.withLock { s in
            (s.isRunning, s.session, s.legacyCloudPullDeferred || s.activeMigrationState?.hasUnreadLegacyHistory == true, s.activeMigrationState.map {
                $0.smallFilesCompleted && $0.conversationsCompleted && $0.failedItems.isEmpty
            } ?? false)
        }
        guard !isRunning else { return }
        // "Try Again" looks for what is gone, too.
        let movesDevice = session?.isRequested == true || !isDeviceMoved
        publishStart(
            isReimport: session?.isRequested ?? isReimport,
            readsHistory: isReimport || isPutOff && session?.isFinished == false,
            movesDeviceFirst: movesDevice,
        )
    }

    private func publishStart(isReimport: Bool, readsHistory: Bool, movesDeviceFirst: Bool, in generation: Int? = nil) {
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            let currentFailed = s.activeMigrationState?.failedItems.count ?? 0
            let startsWithHistory = readsHistory && !movesDeviceFirst
            let phase: MigrationProgress.Phase = startsWithHistory ? .pullingLegacyCloud : .smallFiles
            s.isReimportMode = isReimport
            if readsHistory {
                s.showsLegacyCloudStep = true
                s.legacyCloudPullDeferred = false
            }
            s.legacyPullSucceededThisRun = false
            s.latestProgress = MigrationProgress(phase: phase, completed: startsWithHistory ? s.savedRecords : 0, total: 0, failedCount: currentFailed)
            publishLocked(s)
        }
    }

    /// Resumes or retries migration from `MigrationProgressPage` after a `.stopped` interruption: the session goes on as what
    /// it is, whatever the page passes, and one that runs is only waited for.
    func retryFromFlow(isReimport: Bool) async {
        let (joins, starts) = state.withLock { s -> (Bool, Bool) in
            guard !s.isRunning else { return (true, false) }
            guard s.session != nil else { return (false, false) }
            s.isStarting = true
            return (true, true)
        }
        if starts { startSession(byPerson: true) }
        if !joins {
            guard isReimport else { return startAtLaunch(awaitUserConfirmationOnFirstUpgrade: false) }
            await openSession()
        }
        await waitForBackgroundMigration()
    }

    // MARK: Session

    /// What the timeouts of a pull are measured with.
    var clock: LegacyPullClock {
        get { state.withLock { $0.clock } }
        set { state.withLock { $0.clock = newValue } }
    }

    /// Nil before the first migration, after it was ended, and until the launch has looked for one.
    var currentSession: MigrationSession? {
        state.withLock { s in
            s.session.map { .init(phase: s.isRunning ? .running : $0.isFinished ? .finished : .stopped, isRequested: $0.isRequested) }
        }
    }

    /// How long a migration that brings back what is gone waits for iCloud's first listing.
    var firstListingTimeout: TimeInterval {
        get { state.withLock { $0.firstListingTimeout } }
        set { state.withLock { $0.firstListingTimeout = newValue } }
    }

    /// "Migrate Data": opens the session there is, as it is. Only without one a new one starts. One the app stopped halfway is
    /// the person's from now on: "Try Again" then brings back what is gone, too.
    @MainActor
    func openSession() {
        let isTaken = state.withLock { s -> Bool in
            guard s.session?.isFinished == false, s.session?.isRequested == false, !s.isRunning else { return false }
            s.session?.isRequested = true
            s.isReimportMode = true
            publishLocked(s)
            return true
        }
        if isTaken {
            DataAreaQueue.shared.enqueue { [weak self] in try? self?.saveSessionOnQueue() }
            return
        }
        let isNew = state.withLock { s -> Bool in
            guard s.session == nil else { return false }
            guard !s.isRunning else {
                // The launch may be about to go on with one.
                s.wantsSession = true
                return false
            }
            // Its data area follows when it starts.
            s.session = MigrationSessionRecord(areaIdentity: "", accountToken: nil, isRequested: true)
            s.isStarting = true
            return true
        }
        guard isNew else { return }
        prepareForReimport()
        startSession(byPerson: true)
    }

    /// Goes on with a session that is not finished, after anything that may have ended its run: the app comes to the front,
    /// or the network is back. While it runs that is noted, for the case that this run stops. What only waits for downloads goes
    /// on when some of them are here.
    @discardableResult
    func resumeSession() -> Task<Void, Never> {
        let starts = state.withLock { s -> Bool in
            guard let session = s.session, !s.waitsForDownload else { return false }
            guard !s.isRunning else {
                // Also of one that is finished: it is not, when this run does not get to its end.
                s.resumesAfterRun = true
                return false
            }
            guard !session.isFinished, !s.isInBackground else { return false }
            s.isStarting = true
            return true
        }
        if starts { startSession(byPerson: false) }
        return Task {
            if !starts { await goOnAfterDownloads(once: .someAreHere) }
            await waitForBackgroundMigration()
        }
    }

    private enum Downloads { case someAreHere, allAreHere }

    /// Goes on with what waited for a download, also after the session was finished or ended. Looks at those files only, and
    /// only while something waits. A run goes through the whole old history: while the app is in use it is worth it once for
    /// all of them, and when the app comes to the front for whatever is new.
    private func goOnAfterDownloads(once downloads: Downloads) async {
        guard let area = currentActiveArea(), !area.access.isReadOnly else { return }
        let (waiting, generation) = state.withLock { s in
            (s.isRunning || s.isInBackground ? nil : s.activeMigrationState, s.generation)
        }
        guard let waiting, waiting.matchesAreaIdentity(area.identity), waiting.itemsNotDownloaded?.isEmpty == false else { return }
        let starts = await Task.detached(priority: .utility) { [self] in
            let downloaded = switch downloads {
            case .someAreHere: waiting.itemsDownloadedSince(in: area)
            case .allAreHere: waiting.isEverythingDownloaded(in: area) ? waiting.itemsNotDownloaded ?? [] : []
            }
            return state.withLock { s -> Bool in
                // One that iCloud took off this device again counts anew.
                if downloads == .someAreHere { s.downloadedBefore.formIntersection(downloaded) }
                guard s.generation == generation, !s.isRunning, !s.isInBackground, !downloaded.isSubset(of: s.downloadedBefore)
                else { return false }
                s.downloadedBefore = downloaded
                s.isStarting = true
                return true
            }
        }.value
        if starts { startSession(byPerson: false, afterDownloadsIn: generation) }
    }

    /// After a run that left something waiting: it may be here by now, or a change of the lists says when it is.
    @MainActor
    private func followDownloads() {
        if listChanges == nil {
            listChanges = Publishers.Merge4(
                ConversationManager.shared.conversations.dropFirst().map { _ in () },
                ModelManager.shared.cloudModels.dropFirst().map { _ in () },
                MCPService.shared.servers.dropFirst().map { _ in () },
                ChatTemplateManager.shared.$templates.dropFirst().map { _ in () },
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, state.withLock({ $0.activeMigrationState?.itemsNotDownloaded?.isEmpty == false }) else { return }
                Task { await self.goOnAfterDownloads(once: .allAreHere) }
            }
        }
        Task { await goOnAfterDownloads(once: .allAreHere) }
    }

    /// The finishing button of the page. A session that is not finished goes on.
    func endFinishedSession() {
        guard state.withLock({ $0.session?.isFinished != false }) else { return }
        endSession()
    }

    /// "Later" on the page, wherever the migration stopped.
    func putOff() {
        state.withLock { if $0.session?.isFinished == false { $0.session?.isPutOff = true } }
        DataAreaQueue.shared.enqueue { [weak self] in
            do { try self?.saveSessionOnQueue() } catch {
                Logger.app.errorFile("[Migration] cannot save that the migration was put off, the next launch shows it: \(error.logCode)")
            }
        }
    }

    /// What a launch shows for a migration that began before: nothing when it was put off, and not the first page once more, which
    /// would wait for "Continue" as long as nothing is moved.
    private func asBegun(_ decision: MigrationLaunchDecision) -> MigrationLaunchDecision {
        guard let session = state.withLock({ $0.session }) else { return decision }
        if session.isPutOff == true { return .notNeeded }
        return decision == .intro && !session.isFinished && !session.areaIdentity.isEmpty ? .resumeProgress : decision
    }

    /// The check of "Delete Old Data" found something that is not moved, and "Migrate Data" would only show a session that was
    /// over before that. One that runs or stopped halfway stays, and so does one with failed items: it can try them again.
    func endSessionOverBeforeCheck() {
        let isOver = state.withLock { s in
            s.session?.isFinished == true && !s.isRunning && s.activeMigrationState?.failedItems.isEmpty != false
        }
        if isOver { endSession() }
    }

    /// "Migrate Data" starts a new session after it.
    func endSession() {
        state.withLock { s in
            s.session = nil
            s.wantsSession = false
            s.resumesAfterRun = false
        }
        DataAreaQueue.shared.enqueue { [weak self] in
            do { try self?.saveSessionOnQueue() } catch {
                Logger.app.errorFile("[Migration] cannot remove the ended session: \(error.logCode)")
            }
        }
    }

    /// The system may suspend the app from now on.
    func appDidEnterBackground() {
        state.withLock { s in
            s.isInBackground = true
            s.clock.pause()
        }
    }

    @discardableResult
    func appWillEnterForeground() -> Task<Void, Never> {
        state.withLock { s in
            s.isInBackground = false
            s.clock.resume()
        }
        return resumeSession()
    }

    /// The one place a run of the session starts, whoever asked for it, with `isStarting` set. For what was downloaded it needs
    /// no session, and is not started any more once something else took over from that `generation`.
    private func startSession(byPerson: Bool, afterDownloadsIn generation: Int? = nil) {
        let task = Task.detached(priority: .userInitiated) { [self] in
            await startSessionInTurn(byPerson: byPerson, afterDownloadsIn: generation)
        }
        state.withLock { $0.startTask = task }
    }

    private func startSessionInTurn(byPerson: Bool, afterDownloadsIn generation: Int?) async {
        do {
            // Only to start: a switch to another data area does not wait for the whole run, it stops it.
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
                try await startSessionInActiveArea(byPerson: byPerson, afterDownloadsIn: generation)
            }
        } catch {
            Logger.app.errorFile("[Migration] the session cannot go on: \(error.logCode)")
            // One that is finished stays so on the page.
            if generation == nil || state.withLock({ $0.session?.isFinished == false }) { publishStoppedAfterError() }
        }
        finish { $0.isStarting = false }
    }

    private func startSessionInActiveArea(byPerson: Bool, afterDownloadsIn generation: Int?) async throws {
        // It may have ended, or run again with the data area, while this waited.
        guard state.withLock({ s in
            (generation.map { $0 == s.generation } ?? (s.session != nil)) && s.activeRun == nil && s.launchingGeneration == nil
        }) else { return }
        let area = try await resolveActiveAreaForAction()
        if case let .readOnly(version) = area.access {
            throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
        }
        state.withLock { $0.isStarted = true }
        guard endSession(unlessIn: area) == nil else {
            // The tap said that it runs.
            if byPerson { publishStoppedAfterError() }
            return
        }
        startBackgroundMigrationIfNeeded(for: area, generation: state.withLock { $0.generation }, byPerson: byPerson, isResumed: !byPerson)
    }

    private func beginRun() -> Int {
        state.withLock { s in
            s.lastRun += 1
            s.activeRun = s.lastRun
            s.waitsForDownload = false
            return s.lastRun
        }
    }

    /// The same for what has to wait for a migration, inside `runSerializedOperation`; nil while one runs. One that is only
    /// about to start waits for the turn itself, and starts after `endRun`.
    private func beginRunUnlessMigrating() -> Int? {
        state.withLock { s in
            guard s.launchingGeneration == nil, s.activeRun == nil, !s.isBackgroundLegacyCatchUpRunning else { return nil }
            s.lastRun += 1
            s.activeRun = s.lastRun
            return s.lastRun
        }
    }

    private func endRun(_ run: Int) {
        finish { if $0.activeRun == run { $0.activeRun = nil } }
        // What waits for its turn while conversations are moved.
        Task.detached(priority: .utility) { await ConversationManager.finishFileProviderTitles() }
    }

    /// Whether conversation after conversation may change now, with the app in front: once it is not, nothing can be left for later.
    var isMovingInFront: Bool { state.withLock { $0.activeRun != nil && !$0.isInBackground } }

    // MARK: Rest

    /// The longest rest between two conversations.
    private static let longestRest: Duration = .seconds(5)

    /// Between two conversations of a migration, on a device that is hot or saves power: as long as the last one `took`, or
    /// three times as long when it is about to protect itself. That makes the whole of it two or four times as long, so
    /// minutes stay minutes. It ends as soon as somebody waits for the migration, or time is short.
    private func rest(after took: Duration) async {
        var rested: Duration = .zero
        while let times = restTimes {
            let slice = min(.milliseconds(250), min(took * times, Self.longestRest) - rested)
            guard slice > .zero, (try? await Task.sleep(for: slice)) != nil else { return }
            rested += slice
        }
    }

    /// Nil: it goes on.
    private var restTimes: Int? {
        let (mayRest, provider) = state.withLock { (!$0.isInBackground && !$0.isBackgroundLegacyCatchUpRunning, $0.heatProvider) }
        guard mayRest, !DataAreaSwitchCoordinator.shared.hasWaiting else { return nil }
        let (heat, savesPower) = provider()
        return switch heat {
        case .critical: 3
        case .serious: 1
        default: savesPower ? 1 : nil
        }
    }

    /// Ends something that ran, and with it starts what was asked for meanwhile: in between the session would look stopped.
    private func finish(_ change: @Sendable (inout State) -> Void) {
        let (isNew, goesOn, waits) = state.withLock { s -> (Bool, Bool, Bool) in
            change(&s)
            guard !s.isRunning else { return (false, false, false) }
            s.movesOnlyHistory = false
            let isNew = s.wantsSession && s.session == nil
            let goesOn = s.resumesAfterRun && s.session?.isFinished == false && !s.waitsForDownload && !s.isInBackground
            if isNew { s.session = MigrationSessionRecord(areaIdentity: "", accountToken: nil, isRequested: true) }
            s.wantsSession = false
            s.resumesAfterRun = false
            s.isStarting = isNew || goesOn
            let waiting = s.activeMigrationState?.itemsNotDownloaded ?? []
            s.downloadedBefore.formIntersection(waiting)
            return (isNew, goesOn, !waiting.isEmpty)
        }
        DispatchQueue.main.async { [weak self] in self?.runEnded.send() }
        if isNew { prepareForReimport() }
        if isNew || goesOn {
            startSession(byPerson: isNew)
        } else if waits {
            Task { @MainActor in followDownloads() }
        }
    }

    /// Keeps what came of a run. `isWhole`: it was all that the session is for.
    private func noteRun(_ result: MigrationRunResult, isWhole: Bool, in generation: Int) async -> MigrationSessionRecord? {
        let session = state.withLock { s -> MigrationSessionRecord? in
            guard s.isCurrent(generation) else { return s.session }
            // What is new in the old data for a file that is not downloaded is still to be moved.
            let isWaiting = result.state.itemsNotDownloaded?.isEmpty == false
            s.waitsForDownload = isWaiting && !result.stoppedEarly && !result.legacyPullDeferred
            guard var session = s.session else { return nil }
            let didEverything = !session.isRequested || isWhole && session.lookedForLostConversations == true && !isWaiting
            if didEverything, !result.stoppedEarly, !result.legacyPullDeferred { session.isFinished = true }
            // The app looked, and there was nothing: that is no migration to show.
            let isEmpty = !session.isRequested && session.isFinished && (session.updatedConversations ?? 0) == 0
                && result.smallFilesMigrated == 0 && result.state.failedItems.isEmpty && result.state.oldDatabaseDamage == nil
            s.session = isEmpty ? nil : session
            return s.session
        }
        await saveSession()
        return session
    }

    /// The app's own run ended before it was through, without a `result` by an error: a session that was finished has something
    /// to go on with again. Nothing else would ask for that before the next launch.
    private func noteInterruption(in generation: Int, _ result: MigrationRunResult? = nil) {
        guard result.map({ $0.stoppedEarly || $0.legacyPullDeferred }) ?? true else { return }
        state.withLock { if $0.generation == generation { $0.session?.isFinished = false } }
    }

    /// One more conversation is there. Saved now and then, so that the app may be closed.
    private func noteWrittenConversation(_ id: String, into area: any DataArea) {
        let savesNow = state.withLock { s -> Bool in
            guard let session = s.session, session.areaIdentity.isEmpty || session.areaIdentity == area.identity else { return false }
            if s.session?.updatedIds == nil { s.session?.updatedIds = [] }
            guard s.session?.updatedIds?.insert(id.lowercased()).inserted == true else { return false }
            guard Date().timeIntervalSince(s.sessionSavedAt) >= 2 else { return false }
            s.sessionSavedAt = Date()
            return true
        }
        guard savesNow else { return }
        DataAreaQueue.shared.enqueue { [weak self] in try? self?.saveSessionOnQueue() }
    }

    /// One that was opened before its turn.
    private func noteMovedConversation(_ id: String, into area: any DataArea) {
        let hasSession = state.withLock { s -> Bool in
            // One of the data area before may still be there.
            if let session = s.session, session.areaIdentity.isEmpty || session.areaIdentity == area.identity { return true }
            let earlier = s.movedBeforeSession.flatMap { $0.area == area.identity ? $0.ids : nil } ?? []
            s.movedBeforeSession = (area.identity, earlier.union([id.lowercased()]))
            return false
        }
        if hasSession { noteWrittenConversation(id, into: area) }
    }

    private func noteLookedForLostConversations() async {
        state.withLock { $0.session?.lookedForLostConversations = true }
        await saveSession()
    }

    /// The session for a run that begins with `diskState`. One that is over is only finished, and its saved batches go.
    private func sessionToGoOn(with diskState: MigrationState, stateURL: URL) -> MigrationSessionRecord? {
        let (session, isOver) = state.withLock { s -> (MigrationSessionRecord?, Bool) in
            guard s.session?.isFinished == false, s.session?.isOver(with: diskState) == true else { return (s.session, false) }
            s.session?.isFinished = true
            return (s.session, true)
        }
        if isOver {
            DataAreaQueue.shared.enqueue { [weak self] in
                LegacyPullStage.discard(besideStateFile: stateURL)
                try? self?.saveSessionOnQueue()
            }
        }
        return session
    }

    /// Until iCloud has listed its packages, nobody knows which are gone.
    private func waitForFirstListing(by reconciler: ConversationIndexReconciler?) async {
        guard let reconciler, !reconciler.hasListed else { return }
        await reconciler.waitForListing(timeout: firstListingTimeout)
        // What it changed is on its way to the main thread.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func noteSavedRecords(for area: any DataArea) {
        let count = LegacyPullStage.savedRecords(besideStateFile: MigrationStateStore.fileURL(for: area))
        state.withLock { $0.savedRecords = count }
    }

    /// The session of the last time the app ran, if it is that of `area` and the account in use.
    private func loadSession(for area: any DataArea) async {
        let url = MigrationSessionStore.fileURL(for: area)
        let saved = try? await DataAreaQueue.shared.perform { MigrationSessionStore.read(from: url) }
        state.withLock { s in
            s.sessionURL = url
            if s.session == nil { s.session = saved }
        }
        noteSavedRecords(for: area)
        endSession(unlessIn: area)
        state.withLock { s in
            guard s.session?.areaIdentity == area.identity, let moved = s.movedBeforeSession, moved.area == area.identity else { return }
            if s.session?.updatedIds == nil { s.session?.updatedIds = [] }
            s.session?.updatedIds?.formUnion(moved.ids)
            s.movedBeforeSession = nil
        }
    }

    private func saveSession() async {
        do {
            try await DataAreaQueue.shared.perform { [self] in try saveSessionOnQueue() }
        } catch {
            // It is not known after the app was closed. What is not moved yet is due all the same.
            Logger.app.errorFile("[Migration] cannot save the session: \(error.logCode)")
        }
    }

    /// Always what is true by now, on one queue: an older one never comes after a newer one.
    private func saveSessionOnQueue() throws {
        let (session, url) = state.withLock { ($0.session, $0.sessionURL) }
        guard let url else { return }
        // One that was only tapped belongs to no account yet.
        try MigrationSessionStore.save(session?.areaIdentity.isEmpty == true ? nil : session, to: url)
    }

    private func sessionToken(in area: any DataArea) -> Data? {
        area.kind == .iCloud ? accountToken(of: area) : FDConvDataArea.accountToken
    }

    /// A session never reaches another data area or account. Returns the one that ended.
    @discardableResult
    private func endSession(unlessIn area: any DataArea) -> MigrationSessionRecord? {
        guard let session = state.withLock({ $0.session }), !session.areaIdentity.isEmpty,
              !session.belongs(toArea: area.identity, accountToken: sessionToken(in: area))
        else { return nil }
        state.withLock { $0.savedRecords = 0 }
        endSession()
        return session
    }

    // MARK: Launch Orchestration (Phase 1 -> Reveal List -> Background CloudKit Pull + Phase 2)

    /// Starts the 6.0 launch pipeline off the main thread (returns immediately):
    /// 1. Prepares the data area off-main and evaluates whether `MigrationFlow` should present (Page 1 or Page 2).
    /// 2. On a first upgrade (`awaitUserConfirmationOnFirstUpgrade == true` and decision `.intro`), pauses before Phase 1
    ///    until `confirmFirstUpgradeMigration()` is called when the user taps "Continue", also when nobody sees the app:
    ///    started in the background it moves nothing, and shows the page once it is opened (`holdsOldData`).
    /// 3. Runs Phase 1 (small files + Keychain) and reloads `ModelManager` / `MCPService` / `ChatTemplateManager`
    ///    BEFORE revealing the conversation list (Ato question 4 item 1).
    /// 4. Reveals the conversation list via `ConversationManager.attachDataAreaForLaunch`.
    /// 5. Runs background read-only CloudKit pull (if needed) + Phase 2 conversations newest-to-oldest.
    func startAtLaunch(awaitUserConfirmationOnFirstUpgrade: Bool = false) {
        if awaitUserConfirmationOnFirstUpgrade {
            firstUpgradeHold.withLock { $0.isHolding = true }
        } else {
            letOldDataMove(.pending)
        }
        let listToken = ConversationManager.shared.files.startListing()
        let (gen, previousBg, previousLaunch, previousConfirmGate) = state.withLock {
            s -> (Int, Task<MigrationRunResult?, Never>?, Task<Void, Never>?, CheckedContinuation<Void, Never>?) in
            s.isStarted = true
            s.generation += 1
            s.isReimportMode = false
            s.legacyCloudPullDeferred = false
            s.legacyPullSucceededThisRun = false
            s.updatedConversationCount = 0
            s.movedBeforeSession = nil
            s.waitingForFirstUpgradeConfirmation = false
            s.firstUpgradeConfirmed = false
            let oldBg = s.backgroundTask
            let oldLaunch = s.launchTask
            let oldConfirm = s.firstUpgradeConfirmationGate
            s.backgroundTask = nil
            s.launchTask = nil
            s.firstUpgradeConfirmationGate = nil
            s.launchingGeneration = s.generation
            s.countsIncompletePull = true
            return (s.generation, oldBg, oldLaunch, oldConfirm)
        }
        previousConfirmGate?.resume()
        previousBg?.cancel()
        previousLaunch?.cancel()
        // At once: the first screen takes what it finds as the answer. And once more, after what an earlier start still has to say.
        if Thread.isMainThread, launchDecision.value != .pending { launchDecision.send(.pending) }
        publishLaunchDecision(.pending, in: gen)

        let prepare = ConversationManager.prepareDataAreaAtLaunch
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await runLaunchPipeline(
                prepare: prepare,
                listToken: listToken,
                generation: gen,
                awaitUserConfirmationOnFirstUpgrade: awaitUserConfirmationOnFirstUpgrade,
            )
        }
        state.withLock { s in
            if s.generation == gen { s.launchTask = task }
        }
    }

    /// True while the initial launch pipeline (`startAtLaunch` -> `runLaunchPipeline` -> `SmallFilesCoordinator.activate`)
    /// is still running.
    var isLaunchPipelineInFlight: Bool {
        state.withLock { $0.launchingGeneration != nil }
    }

    /// Awaits completion of the launch pipeline (Phase 1 + SmallFiles reload + conversation list reveal).
    func waitForLaunchReady() async {
        let task = state.withLock { $0.launchTask }
        await task?.value
    }

    /// Awaits completion of both launch and any active background Phase 2 migration task.
    func waitForBackgroundMigration() async {
        await waitForLaunchReady()
        let start = state.withLock { $0.startTask }
        await start?.value
        let bg = state.withLock { $0.backgroundTask }
        _ = await bg?.value
    }

    private func runLaunchPipeline(
        prepare: @escaping @Sendable () throws -> Void,
        listToken: Int,
        generation: Int,
        awaitUserConfirmationOnFirstUpgrade: Bool,
    ) async {
        defer { finish { if $0.launchingGeneration == generation { $0.launchingGeneration = nil } } }
        do {
            try prepare()
        } catch {
            Logger.app.errorFile("[Migration] cannot open data area at launch: \(error.logCode)")
        }
        guard isCurrentGeneration(generation), ConversationManager.shared.files.isCurrentGeneration(listToken) else {
            return
        }
        guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
            // No data area: the models and tools are what the app has without one (the first screen stops waiting).
            await MainActor.run {
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                MCPService.shared.updateFromDatabase()
                ChatTemplateManager.shared.reloadFromStorage()
            }
            LaunchLoadCoordinator.shared.finish(.models)
            LaunchLoadCoordinator.shared.finish(.tools)
            publishLaunchDecision(.notNeeded, in: generation)
            letOldDataMove(.notNeeded, in: generation)
            FDConvSession.removeDeletedPackages()
            await MainActor.run {
                ConversationManager.shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: listToken) {
                    ConversationManager.shared.scanAll()
                }
            }
            return
        }

        adoptPulledHistories(for: area)
        await loadSession(for: area)
        guard isCurrentGeneration(generation) else { return }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let initialState = MigrationStateStore.read(from: stateURL)
        let config = state.withLock { $0.configurationProvider() }
        let hasLegacyDatabase = state.withLock { $0.legacyDatabaseExistsProvider() } && !isOldDatabaseFinished(for: area)
        let decision = asBegun(Self.evaluateLaunchDecision(
            hasLegacyDatabase: hasLegacyDatabase,
            isAreaReadOnly: area.access.isReadOnly,
            state: initialState,
        ))
        let showsLegacyCloud = !config.skipLegacyCloudPull
            && (SyncSettings.isSyncEnabled || initialState.pendingLegacyCloudPull)
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            s.showsLegacyCloudStep = showsLegacyCloud
            s.isReimportMode = s.session?.isRequested == true
            s.updatedConversationCount = initialState.matchesAreaIdentity(area.identity) ? initialState.completedConversations.count : 0
        }
        applyStateSnapshot(initialState, for: area, in: generation)
        publishLaunchDecision(decision, in: generation)

        if awaitUserConfirmationOnFirstUpgrade, decision == .intro {
            await waitForFirstUpgradeConfirmation(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        } else if !ICloudResetRun.holdsWhatIsHere {
            // Else `ICloudResetRun.forgetClosed` lets it: the app opens a conversation by itself, behind the page.
            letOldDataMove(decision, in: generation)
        }

        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        let secretStore = ModelManager.shared.secretStore

        // Phase 1: Migrate local small files FIRST (fast, local-only, never blocks on 60 s CloudKit network wait)
        // so default model and Keychain keys are ready BEFORE showing the conversation list (Ato Q4 item 1).
        let hasSecretFailures = !LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
        let needsPhase1 = !area.access.isReadOnly && !ICloudResetRun.holdsWhatIsHere
            && (!initialState.matchesAreaIdentity(area.identity)
                || !initialState.smallFilesCompleted
                || initialState.hasRetriableSmallFileFailures(maxAutoRetryAttempts: config.maxAutoRetryAttempts)
                || hasSecretFailures
                || oldDatabaseChanges(for: area).smallFiles)
        if needsPhase1 {
            let phase1Orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: nil,
                publishProgress: true,
                generation: generation,
            )
            do {
                let phase1Result = try await phase1Orchestrator.runPhase1SmallFilesOnly(configuration: config)
                applyStateSnapshot(phase1Result.state, for: area, in: generation)
            } catch {
                Logger.app.errorFile("[Migration] Phase 1 small-file migration stopped: \(error.logCode)")
                applyStateSnapshot(MigrationStateStore.read(from: stateURL), for: area, in: generation)
            }
        }

        guard isCurrentGeneration(generation) else { return }

        // Reload all small-file managers BEFORE revealing the conversation list so default model & keys are live.
        await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
        LaunchLoadCoordinator.shared.finish(.models)
        LaunchLoadCoordinator.shared.finish(.tools)
        let afterPhase1 = state.withLock { $0.activeMigrationState } ?? MigrationStateStore.read(from: stateURL)
        let observer = state.withLock { $0.phase1DidCompleteObserver }
        observer?(afterPhase1)

        guard isCurrentGeneration(generation) else { return }

        // Reveal the conversation list (deduplicated merge of indexed files + not-yet-migrated / failed legacy rows).
        await ConversationManager.attachDataAreaForLaunch(area: area, token: listToken)
        DataAreaSwitchCoordinator.shared.continueMoveAfterLaunch()

        guard isCurrentGeneration(generation) else { return }

        if hasLegacyDatabase, !ICloudResetRun.holdsWhatIsHere {
            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: nil,
                publishProgress: false,
                generation: generation,
            )
            if await orchestrator.putBackLostSecrets() { await SmallFilesCoordinator.shared.reloadNow(kinds: [.model, .mcp]) }
            guard isCurrentGeneration(generation) else { return }
        }

        // Start background CloudKit pull + Phase 2 (conversations newest-to-oldest).
        startBackgroundMigrationIfNeeded(for: area, generation: generation, phase1AlreadyRanThisLaunch: needsPhase1)
    }

    /// The data area is another one before the launch has looked, or before "Continue": the first page still waits for its answer,
    /// unless that one has nothing left to upgrade. A page that is there waits also with one that cannot be written: the next one
    /// may be another again. False when nothing waits.
    private func waitsForFirstUpgrade(into area: any DataArea, _ diskState: MigrationState, generation: Int) -> Bool {
        guard holdsOldData else { return false }
        let hasLegacyDatabase = state.withLock { $0.legacyDatabaseExistsProvider }() && !isOldDatabaseFinished(for: area)
        let decision = asBegun(Self.evaluateLaunchDecision(
            hasLegacyDatabase: hasLegacyDatabase,
            isAreaReadOnly: area.access.isReadOnly && launchDecision.value != .intro,
            state: diskState,
        ))
        guard decision == .intro else {
            // Not behind the page of a reset that was closed, as at launch.
            if ICloudResetRun.holdsWhatIsHere { publishLaunchDecision(decision, in: generation) } else { letOldDataMove(decision, in: generation) }
            return false
        }
        publishLaunchDecision(decision, in: generation)
        state.withLock { if $0.isCurrent(generation) { $0.launchingGeneration = generation } }
        let task = Task.detached(priority: .userInitiated) { [self] in
            defer { finish { if $0.launchingGeneration == generation { $0.launchingGeneration = nil } } }
            await waitForFirstUpgradeConfirmation(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return }
            startBackgroundMigrationIfNeeded(for: area, generation: generation)
        }
        state.withLock { s in
            if s.isCurrent(generation) { s.launchTask = task } else { task.cancel() }
        }
        return true
    }

    private func waitForFirstUpgradeConfirmation(generation: Int) async {
        guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                guard s.generation == generation, !s.firstUpgradeConfirmed, !Task.isCancelled else { return true }
                s.waitingForFirstUpgradeConfirmation = true
                s.firstUpgradeConfirmationGate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    private func waitIfPausedBeforePhase2ForTesting(generation: Int) async {
        let shouldPause = state.withLock { $0.shouldPauseBeforePhase2 && $0.generation == generation }
        guard shouldPause, !Task.isCancelled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                guard s.shouldPauseBeforePhase2, s.generation == generation, !Task.isCancelled else { return true }
                s.pausePhase2Gate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Starts background CloudKit pull + Phase 2 migration for `area` if any work remains, or as the unfinished session of
    /// "Migrate Data", which goes through everything. `byPerson`: "Try Again". `isResumed`: a run of this session stopped before.
    private func startBackgroundMigrationIfNeeded(
        for area: any DataArea,
        generation: Int,
        phase1AlreadyRanThisLaunch: Bool = false,
        byPerson: Bool = false,
        isResumed: Bool = false,
    ) {
        let stateURL = MigrationStateStore.fileURL(for: area)
        let diskState = MigrationStateStore.read(from: stateURL)
        applyStateSnapshot(diskState, for: area, in: generation)
        guard !area.access.isReadOnly else {
            // After "Continue" or "Try Again" the page would wait for ever.
            if state.withLock({ $0.latestProgress.isMigrating }) { publishStoppedAfterError(in: generation) }
            return
        }
        // Once the person leaves the page about that, `handleActiveAreaChanged` comes here again.
        guard !ICloudResetRun.holdsWhatIsHere else { return }

        let token = sessionToken(in: area)
        var stateHere = diskState
        stateHere.prepareForAreaIdentity(area.identity)
        let pullBefore = stateHere.legacyPullCompletedAtMs ?? 0
        state.withLock { s in
            s.sessionURL = MigrationSessionStore.fileURL(for: area)
            if s.session?.areaIdentity.isEmpty == true {
                s.session?.areaIdentity = area.identity
                s.session?.accountToken = token
                s.session?.legacyPullBefore = pullBefore
            }
        }
        let session = sessionToGoOn(with: diskState, stateURL: stateURL)
        let isRequested = session?.isRequested == true && session?.isFinished == false
        let config = state.withLock { $0.configurationProvider() }
        let hasRetriableConversations = diskState.failedItems.values.contains {
            $0.kind == .conversation && $0.attempts < config.maxAutoRetryAttempts
        }
        let hasRetriableSmallFiles = !phase1AlreadyRanThisLaunch
            && diskState.hasRetriableSmallFileFailures(maxAutoRetryAttempts: config.maxAutoRetryAttempts)
        let needsCatchUp = Self.needsLegacyHistoryCatchUp(
            state: diskState,
            areaIdentity: area.identity,
            syncEnabled: SyncSettings.isSyncEnabled,
        )
        let changes = oldDatabaseChanges(for: area)
        let isDeviceUnfinished = !diskState.matchesAreaIdentity(area.identity)
            || changes.smallFiles || changes.conversations
            || !diskState.smallFilesCompleted
            || !diskState.conversationsCompleted
            || hasRetriableConversations
            || hasRetriableSmallFiles
            || diskState.hasDeviceItemsNotDownloaded
        let needsWork = isDeviceUnfinished || needsCatchUp
        if needsCatchUp {
            // Conversations were migrated earlier (for example on 6.0.0 builds 691/692) but the previous iCloud history
            // never finished pulling: pull it now and migrate what it brings, once per launch, automatically.
            Logger.app.infoFile("[Migration] previous iCloud history not merged yet; running catch-up pull and migration")
        }
        guard needsWork || isRequested || byPerson else {
            if session?.isFinished == false, !diskState.isLegacyPullWaitingForPerson(maxAutoRetryAttempts: config.maxAutoRetryAttempts) {
                // Everything was done when the app was closed.
                state.withLock { $0.session?.isFinished = true }
                DataAreaQueue.shared.enqueue { [weak self] in try? self?.saveSessionOnQueue() }
            }
            if !config.skipLegacyCloudPull, diskState.legacyPullCompletedOnce {
                Logger.syncEngine.infoFile(diskState.legacyPullSkippedLogLine)
            }
            closeLegacyReaderIfMigrationComplete(diskState, for: area)
            let doneCount = if let session {
                session.updatedConversations ?? 0
            } else {
                diskState.matchesAreaIdentity(area.identity) ? diskState.completedConversations.count : 0
            }
            state.withLock { if $0.isCurrent(generation) { $0.updatedConversationCount = doneCount } }
            publishProgress(MigrationProgress(
                phase: .completed,
                completed: doneCount,
                total: doneCount,
                failedCount: diskState.failedItems.count,
            ), in: generation)
            compareDeletions(for: area, diskState, generation: generation)
            return
        }

        if session == nil {
            var new = MigrationSessionRecord(areaIdentity: area.identity, accountToken: token, isRequested: false)
            new.legacyPullBefore = pullBefore
            state.withLock { [new] s in
                s.session = new
                if let moved = s.movedBeforeSession, moved.area == area.identity { s.session?.updatedIds = moved.ids }
                s.movedBeforeSession = nil
            }
        }
        let countsIncompletePull = byPerson || !isResumed && state.withLock { s -> Bool in
            defer { s.countsIncompletePull = false }
            return s.countsIncompletePull
        }
        let bringsBack = isRequested && (byPerson || session?.lookedForLostConversations != true)
        // Looked for again, with what was deleted since.
        if bringsBack { state.withLock { $0.session?.lookedForLostConversations = nil } }
        let movesDevice = isDeviceUnfinished || bringsBack || byPerson && !diskState.failedItems.isEmpty
        let run = beginRun()
        let task = Task.detached(priority: .utility) { [weak self] () -> MigrationRunResult? in
            guard let self else { return nil }
            defer { endRun(run) }
            if isRequested { publishStart(isReimport: true, readsHistory: true, movesDeviceFirst: movesDevice, in: generation) }
            await saveSession()
            // Optionally pause before Phase 2 starts so unit tests can exercise mid-migration actions deterministically
            // after `waitForLaunchReady()` returns.
            await waitIfPausedBeforePhase2ForTesting(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return nil }
            let reconciler = ConversationManager.shared.files.activeReconciler
            if bringsBack {
                await waitForFirstListing(by: reconciler)
                guard isCurrentGeneration(generation), !Task.isCancelled else { return nil }
            }
            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            var runConfig = state.withLock { $0.configurationProvider() }
            if phase1AlreadyRanThisLaunch {
                runConfig.skipSmallFilesWhenNoPullChanges = true
            }
            let hasBlockedPullItems = diskState.legacyPullBlockedItems?.isEmpty == false
            if !SyncSettings.isSyncEnabled, !diskState.pendingLegacyCloudPull, !hasBlockedPullItems {
                runConfig.skipLegacyCloudPull = true
            }
            if state.withLock({ $0.holdsLegacyPull }) { runConfig.skipLegacyCloudPull = true }
            if byPerson { runConfig.includeExhaustedRetries = true }
            if isRequested { runConfig.goThroughEverything(bringsBack: bringsBack) }
            runConfig.onlyPulledConversations = !movesDevice
            runConfig.countsIncompletePullAttempt = countsIncompletePull
            state.withLock { s in
                guard s.isCurrent(generation) else { return }
                s.legacyCloudPullDeferred = false
                s.legacyPullSucceededThisRun = false
                s.showsLegacyCloudStep = isRequested || !runConfig.skipLegacyCloudPull
                    && (SyncSettings.isSyncEnabled || diskState.pendingLegacyCloudPull || hasBlockedPullItems)
            }
            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
                generation: generation,
            )
            do {
                let result = try await runDeviceFirst(orchestrator, configuration: runConfig, for: area, generation: generation)
                noteSavedRecords(for: area)
                guard isCurrentGeneration(generation) else { return result }
                // Drain the index reconciler and flush its main-queue adoption BEFORE retiring the read-only legacy
                // overlay via `applyStateSnapshot` so newly migrated conversations never vanish between Phase 2 and
                // index delivery.
                if let reconciler {
                    await reconciler.drain()
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
                guard isCurrentGeneration(generation) else { return result }
                noteInterruption(in: generation, result)
                let noted = await noteRun(result, isWhole: isRequested, in: generation)
                let updatedCount = if let noted {
                    noted.updatedConversations ?? 0
                } else {
                    max(result.conversationsMigrated, result.state.completedConversations.count)
                }
                state.withLock { s in
                    guard s.isCurrent(generation) else { return }
                    s.legacyCloudPullDeferred = result.legacyPullDeferred || (!isRequested && result.state.hasUnreadLegacyHistory)
                    s.updatedConversationCount = updatedCount
                }
                applyStateSnapshot(result.state, for: area, in: generation)
                if result.legacyPullHadSmallFileChanges || result.smallFilesMigrated > 0 {
                    await SmallFilesCoordinator.shared.reloadNow()
                }
                await MainActor.run {
                    ConversationManager.shared.scanAll()
                    DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
                }
                if !result.stoppedEarly {
                    closeLegacyReaderIfMigrationComplete(result.state, for: area)
                    publishProgress(MigrationProgress(
                        phase: .completed,
                        completed: updatedCount,
                        total: updatedCount,
                        failedCount: result.state.failedItems.count,
                    ), in: generation)
                }
                return result
            } catch {
                Logger.app.errorFile("[Migration] background migration ended with error: \(error.logCode)")
                noteSavedRecords(for: area)
                noteInterruption(in: generation)
                await saveSession()
                let latest = MigrationStateStore.read(from: stateURL)
                applyStateSnapshot(latest, for: area, in: generation)
                let reached = state.withLock { $0.latestProgress }
                publishProgress(MigrationProgress(phase: .stopped, completed: reached.completed, total: reached.total, failedCount: latest.failedItems.count), in: generation)
                return nil
            }
        }
        state.withLock { s in
            if s.generation == generation {
                s.backgroundTask = task
            } else {
                task.cancel()
            }
        }
    }

    // MARK: Deleted on Another Device

    /// Once, when nothing else is to be moved: looks whether 5.x went on here with a conversation that was deleted on another
    /// device. 6.0.1 did not move those (`MigrationState.deletionsToCompare`). Nobody waits for it, and no page shows it.
    private func compareDeletions(for area: any DataArea, _ diskState: MigrationState, generation: Int) {
        guard diskState.hasDeletionsToCompare(inArea: area.identity),
              oldDatabase(AppEnvironment.current.legacyDatabase, for: area).hasLegacyDatabase
        else { return }
        let run = beginRun()
        let task = Task.detached(priority: .utility) { [weak self] () -> MigrationRunResult? in
            guard let self else { return nil }
            defer { endRun(run) }
            guard isCurrentGeneration(generation), !Task.isCancelled else { return nil }
            let reconciler = ConversationManager.shared.files.activeReconciler
            let orchestrator = await makeOrchestrator(
                area: area,
                secretStore: ModelManager.shared.secretStore,
                localModels: MainActor.run { FDConvSession.localModelNames() },
                reconciler: reconciler,
                publishProgress: false,
                isQuiet: true,
                generation: generation,
            )
            var movedCount = 0
            do {
                movedCount = try await orchestrator.compareDeletions()
            } catch {
                Logger.app.errorFile("[Migration] deleted conversations cannot be compared with the old database now: \(error.logCode)")
            }
            let latest = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
            applyStateSnapshot(latest, for: area, in: generation)
            closeLegacyReaderIfMigrationComplete(latest, for: area)
            guard movedCount > 0, isCurrentGeneration(generation) else { return nil }
            if let reconciler {
                await reconciler.drain()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
            await MainActor.run {
                ConversationManager.shared.scanAll()
                DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
            }
            return nil
        }
        state.withLock { s in
            if s.generation == generation { s.backgroundTask = task } else { task.cancel() }
        }
    }

    // MARK: This Device First

    /// One migration in two runs: what is on this device can be used from the first one on, and the second one reads the old
    /// iCloud history and moves what that adds. With `onlyPulledConversations` an earlier start did the first.
    private func runDeviceFirst(
        _ orchestrator: DataAreaMigrationOrchestrator,
        configuration: DataAreaMigrationOrchestrator.Configuration,
        for area: any DataArea,
        generation: Int,
    ) async throws -> MigrationRunResult {
        if configuration.forceLegacyCloudPull { try forgetErasedHistory(for: area) }
        guard !configuration.skipLegacyCloudPull else { return try await orchestrator.run(configuration: configuration) }
        guard !configuration.onlyPulledConversations else { return try await runHistory(orchestrator, configuration: configuration, generation: generation) }
        var ofDevice = configuration
        ofDevice.skipLegacyCloudPull = true
        ofDevice.forceLegacyCloudPull = false
        let failedBefore = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).failedItems
        let moved = try await orchestrator.run(configuration: ofDevice)
        guard !moved.stoppedEarly, isCurrentGeneration(generation) else { return moved }
        await showMovedDevice(moved, in: area, generation: generation)

        var ofHistory = configuration
        ofHistory.onlyPulledConversations = true
        ofHistory.skipSmallFilesWhenNoPullChanges = true
        // What was gone is back, or counts as not moved until the history is read. What is deleted from then on stays deleted.
        if state.withLock({ $0.session?.lookedForLostConversations == true }) { ofHistory.restoresLostConversations = false }
        ofHistory.failuresBefore = Set(moved.state.failedItems.filter { failedBefore[$0.key]?.attempts != $0.value.attempts }.keys)
        var result = try await runHistory(orchestrator, configuration: ofHistory, generation: generation)
        result.smallFilesMigrated += moved.smallFilesMigrated
        result.conversationsMigrated += moved.conversationsMigrated
        return result
    }

    private func runHistory(
        _ orchestrator: DataAreaMigrationOrchestrator, configuration: DataAreaMigrationOrchestrator.Configuration, generation: Int,
    ) async throws -> MigrationRunResult {
        // What of this device only waits for a download is gone through again, and nothing of it is new.
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            s.movesOnlyHistory = true
            // Its numbers are not those of the history.
            if s.latestProgress.phase == .conversations { s.latestProgress = MigrationProgress(phase: .conversations, failedCount: s.latestProgress.failedCount) }
        }
        var configuration = configuration
        configuration.endsWhenPullIsDeferred = true
        return try await orchestrator.run(configuration: configuration)
    }

    /// The list has everything of this device before the old database is left out of it, as at the end of a migration.
    private func showMovedDevice(_ moved: MigrationRunResult, in area: any DataArea, generation: Int) async {
        if let reconciler = ConversationManager.shared.files.activeReconciler {
            await reconciler.drain()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
        applyStateSnapshot(moved.state, for: area, in: generation)
        if moved.smallFilesMigrated > 0 { await SmallFilesCoordinator.shared.reloadNow() }
        await MainActor.run {
            ConversationManager.shared.scanAll()
            DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
        }
    }

    // MARK: On-Demand Mid-Migration Single-Conversation Conversion (Ato Q4 item 3)

    /// Advances an unfinished legacy 5.x CloudKit catch-up pull cleanly during a `BGProcessingTask` wake.
    ///
    /// Never runs while waiting for first-upgrade confirmation, while a data-area switch is in progress, or while
    /// another migration pass is already active. Respects `Task.isCancelled`, `stopAndWait()`, and `timeout`, flushing
    /// its checkpoint and preserving resumable `LegacyPullStage` batches cleanly on early stop.
    func advanceLegacyHistoryPullInBackground(
        for area: any DataArea,
        timeout: TimeInterval,
    ) async -> BackgroundLegacyPullOutcome {
        guard !area.access.isReadOnly, SyncSettings.isSyncEnabled else { return .notNeeded }
        guard !isAwaitingFirstUpgradeConfirmation, !DataAreaSwitchCoordinator.shared.isTransitioning,
              !state.withLock({ $0.holdsLegacyPull }), !ICloudResetRun.holdsWhatIsHere
        else {
            return .skippedBusy
        }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let diskState = MigrationStateStore.read(from: stateURL)
        let configuredMaxAutoRetryAttempts = state.withLock { $0.configurationProvider().maxAutoRetryAttempts }
        let session = state.withLock { $0.session }
        let hasLooked = session?.lookedForLostConversations == true
        let isRequested = session?.isRequested == true && session?.isFinished == false && session?.isOver(with: diskState) != true
            && session?.belongs(toArea: area.identity, accountToken: sessionToken(in: area)) == true
        guard isRequested || Self.needsLegacyHistoryCatchUp(
            state: diskState,
            areaIdentity: area.identity,
            syncEnabled: true,
        ) && !diskState.isLegacyPullWaitingForPerson(maxAutoRetryAttempts: configuredMaxAutoRetryAttempts) else {
            return .notNeeded
        }
        guard !Task.isCancelled else { return .stoppedEarly }
        if state.withLock({ $0.waitsForDownload && !$0.isRunning }) {
            let downloaded = diskState.itemsDownloadedSince(in: area)
            let isNew = state.withLock { s -> Bool in
                defer { s.downloadedBefore = downloaded }
                return !downloaded.isSubset(of: s.downloadedBefore)
            }
            guard isNew else { return .notNeeded }
        }
        let changes = oldDatabaseChanges(for: area)
        let movesDevice = isRequested && !hasLooked
            || !diskState.matchesAreaIdentity(area.identity) || !diskState.smallFilesCompleted || !diskState.conversationsCompleted
            || changes.smallFiles || changes.conversations
            || diskState.failedItems.values.contains { $0.attempts < configuredMaxAutoRetryAttempts }

        let (acquired, generation) = state.withLock { s -> (Bool, Int) in
            guard !s.isRunning else { return (false, s.generation) }
            s.isBackgroundLegacyCatchUpRunning = true
            s.waitsForDownload = false
            // The system keeps the app awake for this.
            s.clock.resume()
            return (true, s.generation)
        }
        guard acquired else { return .skippedBusy }

        let catchUpTask = Task.detached(priority: .utility) { [weak self] () -> BackgroundLegacyPullOutcome in
            guard let self else { return .stoppedEarly }
            defer {
                finish { s in
                    s.isBackgroundLegacyCatchUpRunning = false
                    s.backgroundLegacyCatchUpTask = nil
                    if s.isInBackground { s.clock.pause() }
                }
            }
            guard isCurrentGeneration(generation), !Task.isCancelled else { return .stoppedEarly }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let reconciler = ConversationManager.shared.files.activeReconciler
            if isRequested, !hasLooked { await waitForFirstListing(by: reconciler) }
            guard isCurrentGeneration(generation), !Task.isCancelled else { return .stoppedEarly }
            let secretStore = ModelManager.shared.secretStore
            var runConfig = state.withLock { $0.configurationProvider() }
            runConfig.legacyPullTimeout = max(1, min(runConfig.legacyPullTimeout, timeout))
            runConfig.skipSmallFilesWhenNoPullChanges = true
            runConfig.skipLegacyCloudPull = false
            runConfig.onlyPulledConversations = !movesDevice
            runConfig.countsIncompletePullAttempt = false
            if isRequested {
                runConfig.goThroughEverything(bringsBack: !hasLooked)
                publishStart(isReimport: true, readsHistory: true, movesDeviceFirst: movesDevice, in: generation)
            }

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: isRequested,
                generation: generation,
            )
            do {
                let result = try await runDeviceFirst(orchestrator, configuration: runConfig, for: area, generation: generation)
                noteSavedRecords(for: area)
                guard isCurrentGeneration(generation) else { return .stoppedEarly }
                if let reconciler {
                    await reconciler.drain()
                }
                noteInterruption(in: generation, result)
                let noted = await noteRun(result, isWhole: isRequested, in: generation)
                state.withLock { s in
                    guard s.isCurrent(generation) else { return }
                    s.legacyCloudPullDeferred = result.legacyPullDeferred || (!isRequested && result.state.hasUnreadLegacyHistory)
                }
                applyStateSnapshot(result.state, for: area, in: generation)
                if result.legacyPullHadSmallFileChanges || result.smallFilesMigrated > 0 {
                    await SmallFilesCoordinator.shared.reloadNow()
                }
                if result.stoppedEarly || Task.isCancelled {
                    return .stoppedEarly
                }
                if isRequested {
                    let count = noted?.updatedConversations ?? 0
                    publishProgress(MigrationProgress(phase: .completed, completed: count, total: count, failedCount: result.state.failedItems.count), in: generation)
                }
                if result.state.isLegacyPullWaitingForPerson(maxAutoRetryAttempts: runConfig.maxAutoRetryAttempts) {
                    return .notNeeded
                }
                if result.legacyPullDeferred
                    || result.state.pendingLegacyCloudPull
                    || result.state.legacyPullBlockedItems?.isEmpty == false
                {
                    return .deferred
                }
                closeLegacyReaderIfMigrationComplete(result.state, for: area)
                return .completed
            } catch {
                Logger.app.errorFile("[BackgroundSync] legacy history catch-up failed: \(error.logCode)")
                noteInterruption(in: generation)
                if isRequested { publishStoppedAfterError(in: generation) }
                return .deferred
            }
        }

        let cancelledImmediately = state.withLock { s -> Bool in
            guard s.isBackgroundLegacyCatchUpRunning else { return false }
            if s.generation != generation {
                return true
            }
            s.backgroundLegacyCatchUpTask = catchUpTask
            return false
        }
        if cancelledImmediately {
            catchUpTask.cancel()
        }

        return await withTaskCancellationHandler {
            await catchUpTask.value
        } onCancel: {
            catchUpTask.cancel()
        }
    }

    /// Migrates one not-yet-migrated conversation on-demand asynchronously on `DataAreaQueue.conversation(id)`.
    @discardableResult
    func ensureConversationMigrated(id: Conversation.ID) async throws -> SingleConversationMigrationOutcome {
        let area: (any DataArea)? = try await DataAreaQueue.shared.perform {
            if let active = FDConvDataArea.activeArea { return active }
            guard let root = try? FDConvSession.packageRoot() else { return nil }
            return DataAreaRegistry.area(containing: root)
        }
        guard let area else { return .notFoundInLegacyDB }
        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        return try await DataAreaQueue.conversation(id.lowercased()).perform {
            try self.ensureConversationMigratedOnQueue(
                id: id,
                area: area,
                legacyReader: legacyDB,
                localModels: localModels,
            )
        }
    }

    /// Synchronous on-demand migration for callers ALREADY executing on `DataAreaQueue.conversation(id)`
    /// (`FDConvSession.openOnQueue` and `ConversationManager.describeConversationOnQueue`).
    /// Never modifies `Objects.db`; verifies the written package and records completion in `Local/migration.json`.
    @discardableResult
    func ensureConversationMigratedOnQueue(
        id: Conversation.ID,
        area: any DataArea,
        legacyReader: any LegacyDatabaseReading,
        localModels: [String: String],
    ) throws -> SingleConversationMigrationOutcome {
        // It is not in the old database, which may be one that cannot be read now.
        guard !ConversationManager.shared.files.isMadeHere(id) else { return .notFoundInLegacyDB }
        let legacyReader = oldDatabase(legacyReader, movingInto: area)
        let stateURL = MigrationStateStore.fileURL(for: area)
        let reconciler = ConversationManager.shared.files.activeReconciler
        let failureHook = state.withLock { $0.itemFailureHook }
        do {
            let outcome = try DataAreaMigrationOrchestrator.migrateSingleConversationOnQueue(
                id: id,
                area: area,
                legacyReader: legacyReader,
                migrationStateURL: stateURL,
                localModels: localModels,
                reconciler: reconciler,
                itemFailureHook: failureHook,
            )
            if case .migrated = outcome { noteMovedConversation(id, into: area) }
            let updated = MigrationStateStore.read(from: stateURL)
            if state.withLock({ $0.isStarted || $0.activeMigrationState != nil }) {
                applyStateSnapshot(updated, for: area)
            }
            return outcome
        } catch {
            let updated = MigrationStateStore.read(from: stateURL)
            applyStateSnapshot(updated, for: area)
            throw error
        }
    }

    // MARK: Settings Actions ("Re-import from Previous iCloud" & "Try Again")

    /// Forces a read-only CloudKit pull from the legacy `FlowDownSync` zone and idempotently merges any missing or
    /// newer items into the active 6.0 data area (table 5). Never modifies `Objects.db` or uploads to CloudKit.
    /// Serialized through `DataAreaSwitchCoordinator` so it never races with sync switches, account changes, or erase
    /// (Ato 5824 M2).
    func reimportFromPreviousICloud() async throws -> DataAreaReimportOutcome {
        try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in try await reimportSerialized() }
    }

    /// For "Delete Old Data", inside `runSerializedOperation`: does what "Migrate Data" does once more, because 5.x may have
    /// been used since, here or on another device. Throws when something may be left that exists only in the old data:
    /// `UnreadableConversationFile` when that is for a file the person can do something about. `didRead` gets how many items of
    /// the old iCloud history are read so far, also when no page is to see the run. `isSignedOut`: there is no account whose history
    /// could be read. It is not deleted then either, and only the database is gone through. `mayBeUnreadable`: the person knows that
    /// the database cannot be read, or not all of it, and has it deleted all the same. What can be read by now is gone through.
    /// `writtenSinceErase`: nor is anything moved of what 5.x wrote after everything was erased. The person knows how much that is,
    /// of the database as it was then. `keepsDatabase`: it is another account's and stays, whatever is in it.
    func moveOldDataBeforeDeletion(
        isSignedOut: Bool = false, keepsDatabase: Bool = false, mayBeUnreadable: Bool = false, writtenSinceErase asked: OldDatabaseFingerprint? = nil,
        didRead: (@Sendable (Int) -> Void)? = nil,
    ) async throws {
        // What the person asked to bring back may be in the old data only. Signed out, the old iCloud history alone keeps that open
        // once everything on this device was looked at.
        let isUnfinished = state.withLock { s in
            s.session.map { $0.isRequested && !$0.isFinished && !(isSignedOut && $0.lookedForLostConversations == true) } ?? false
        }
        guard !isUnfinished else { throw LegacyDataCleanupError.migrationNotFinished }
        let database = AppEnvironment.current.legacyDatabase
        // Not `hasLegacyDatabase`: the folder is gone when only the old iCloud data could not be deleted the last time.
        let hasDatabase = !keepsDatabase && FileManager.default.fileExists(atPath: database.databaseLocation.path)
        guard hasDatabase || !isSignedOut && isCloudSyncSupported() else { return }
        let area = try await resolveActiveAreaForAction()
        let recordURL = OldDatabaseRecordStore.fileURL(for: area)
        let record = try OldDatabaseRecordStore.read(from: recordURL)
        guard !(isSignedOut && hasDatabase && isOldDatabaseOfAccount) else { throw LegacyDataCleanupError.oldICloudNotRead }
        // It may still be open as it was before 5.x wrote to it.
        database.close()
        database.expectHiddenDamage(record?.hiddenDamage)
        let isUnreadable = mayBeUnreadable && hasDatabase && (try? database.conversationActiveIdentifiers()) == nil
        let written = oldDatabaseWrittenSinceErase(for: area)?.now
        // Of one that was erased nothing is missed, unless 5.x wrote to it since.
        let isDamaged = hasDatabase && (record?.isErased != true || written != nil) && (try? database.legacyDamage()) != nil
        guard mayBeUnreadable || !isDamaged, isUnreadable || isDamaged || written == nil || written == asked else {
            throw LegacyDataCleanupError.notChecked
        }
        // After "Erase All Data" the old iCloud history would bring back what was erased, also into the data on this device: the
        // history is that of the account signed in now.
        let token = FDConvDataArea.accountToken
        let isGoneThrough = isSignedOut ? record?.isErased == true : record?.isHistoryErased(area: area.identity, token: token) == true
        if !isGoneThrough, !(isUnreadable && isSignedOut) {
            let stateURL = MigrationStateStore.fileURL(for: area)
            let before = MigrationStateStore.read(from: stateURL)
            // A page that shows what came out stays as it is. Signed out, so does a migration that waits for the old iCloud history.
            let outcome = try await reimportSerialized(
                isQuiet: isSignedOut || state.withLock { $0.session?.isFinished == true }, repairsDamagedConversations: true, readsHistory: !isSignedOut,
                readsDatabase: !isUnreadable, erasedUsers: record?.erasedUsers(token: token, known: before.completedLegacyPullAccounts) ?? [], didRead: didRead,
            )
            if outcome.deferred, !before.pendingLegacyCloudPull {
                // Offline: nothing is due that was not before, and the next attempt reads the history again.
                let restored = try MigrationStateStore.update(at: stateURL) { $0.pendingLegacyCloudPull = false }
                state.withLock { $0.legacyCloudPullDeferred = false }
                applyStateSnapshot(restored, for: area)
            }
            if let name = outcome.result.unreadablePackage { throw UnreadableConversationFile(name: name) }
            guard !outcome.deferred else { throw LegacyDataCleanupError.oldICloudNotRead }
            guard outcome.result.stoppedEarly || !outcome.hasItemsLeft else { throw LegacyDataCleanupError.migrationNotFinished }
            let isEverythingMoved = isSignedOut
                ? !outcome.result.stoppedEarly && outcome.result.damagedConversations == 0 : outcome.isEverythingMoved
            guard isEverythingMoved, LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty else {
                throw LegacyDataCleanupError.notChecked
            }
        }
        guard hasDatabase, !isUnreadable, !isDamaged else { return }
        // While the iCloud Drive of its account is not in use nothing of it was moved just now: it must be as it was when that one had
        // everything.
        guard let fingerprint = OldDatabaseFingerprint(databaseAt: database.databaseLocation),
              try fingerprint == written ?? OldDatabaseRecordStore.read(from: recordURL)?.moved
        else { throw LegacyDataCleanupError.notChecked }
    }

    private func reimportSerialized(
        isQuiet: Bool = false, repairsDamagedConversations: Bool = false, readsHistory: Bool = true, readsDatabase: Bool = true,
        erasedUsers: Set<String> = [], didRead: (@Sendable (Int) -> Void)? = nil,
    ) async throws -> DataAreaReimportOutcome {
        await stopAndWait(isQuiet: isQuiet)
        letOldDataMove(.notNeeded)
        let run = beginRun()
        defer { endRun(run) }

        let area = try await resolveActiveAreaForAction()
        if case let .readOnly(version) = area.access {
            throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
        }

        let gen = state.withLock { s -> Int in
            s.isStarted = true
            s.generation += 1
            guard !isQuiet else { return s.generation }
            s.isReimportMode = true
            s.showsLegacyCloudStep = true
            s.legacyCloudPullDeferred = false
            s.legacyPullSucceededThisRun = false
            s.updatedConversationCount = 0
            return s.generation
        }

        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        let secretStore = ModelManager.shared.secretStore
        let reconciler = ConversationManager.shared.files.activeReconciler
        var config = state.withLock { $0.configurationProvider() }
        config.forceLegacyCloudPull = true
        config.includeExhaustedRetries = true
        config.skipLegacyCloudPull = !readsHistory
        config.repairsDamagedConversations = repairsDamagedConversations
        config.erasedPullAccounts = erasedUsers

        let orchestrator = makeOrchestrator(
            area: area,
            secretStore: secretStore,
            localModels: localModels,
            reconciler: reconciler,
            publishProgress: true,
            isQuiet: isQuiet,
            mayRest: false,
            readsDatabase: readsDatabase,
            didRead: didRead,
            generation: gen,
        )
        let result: MigrationRunResult
        do {
            result = try await orchestrator.run(configuration: config)
        } catch {
            if !isQuiet { publishStoppedAfterError(in: gen) }
            throw error
        }
        noteSavedRecords(for: area)
        if isCurrentGeneration(gen) {
            if !isQuiet { _ = await noteRun(result, isWhole: false, in: gen) }
            state.withLock { s in
                guard !isQuiet, s.isCurrent(gen) else { return }
                s.legacyCloudPullDeferred = result.legacyPullDeferred
                s.updatedConversationCount = result.conversationsMigrated
            }
            applyStateSnapshot(result.state, for: area, in: gen)
        }
        await SmallFilesCoordinator.shared.reloadNow()
        if let reconciler {
            await reconciler.drain()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await MainActor.run {
            ConversationManager.shared.scanAll()
            DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
        }
        if !result.stoppedEarly {
            closeLegacyReaderIfMigrationComplete(result.state, for: area)
            if !isQuiet {
                publishProgress(MigrationProgress(
                    phase: .completed,
                    completed: result.conversationsMigrated,
                    total: result.conversationsMigrated,
                    failedCount: result.state.failedItems.count,
                ), in: gen)
            }
        }
        return DataAreaReimportOutcome(deferred: result.legacyPullDeferred, result: result)
    }

    /// Manually retries all failed items (ignoring the 3-attempt automatic cap; `includeExhaustedRetries: true`).
    /// Serialized through `DataAreaSwitchCoordinator` to prevent re-entrancy or races with area switches (Ato 5824 M2).
    /// While a migration runs it is only waited for: it goes on, and retries what it is due to retry.
    @discardableResult
    func retryFailedItems() async throws -> MigrationRunResult {
        guard !state.withLock({ $0.isRunning }) else {
            await waitForBackgroundMigration()
            var result = MigrationRunResult()
            result.state = currentState ?? .init()
            return result
        }
        return try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
            await stopAndWait()
            let run = beginRun()
            defer { endRun(run) }

            let area = try await resolveActiveAreaForAction()
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
            }

            let stateURL = MigrationStateStore.fileURL(for: area)
            let previouslyFailedConvIds = MigrationStateStore.read(from: stateURL).failedConversationIds

            let gen = state.withLock { s -> Int in
                s.isStarted = true
                s.generation += 1
                s.isReimportMode = s.session?.isRequested == true
                s.legacyCloudPullDeferred = false
                s.legacyPullSucceededThisRun = false
                return s.generation
            }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var config = state.withLock { $0.configurationProvider() }
            config.includeExhaustedRetries = true
            // What "Migrate Data" could not bring back is among what failed.
            let session = state.withLock { $0.session }
            config.restoresLostConversations = session?.isRequested == true
            config.restoresOnlyFailed = session?.lookedForLostConversations == true
            // The pulled part of a failed item is in the saved batches of the pull, not in `Objects.db`.
            let retryState = MigrationStateStore.read(from: stateURL)
            config.skipLegacyCloudPull = !retryState.pendingLegacyCloudPull && retryState.legacyPullBlockedItems?.isEmpty != false

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
                mayRest: false,
                generation: gen,
            )
            let result: MigrationRunResult
            do {
                result = try await orchestrator.run(configuration: config)
            } catch {
                publishStoppedAfterError(in: gen)
                throw error
            }
            noteSavedRecords(for: area)
            if isCurrentGeneration(gen) {
                let noted = await noteRun(result, isWhole: false, in: gen)
                state.withLock { s in
                    guard s.isCurrent(gen) else { return }
                    s.legacyCloudPullDeferred = result.legacyPullDeferred || result.state.hasUnreadLegacyHistory
                    s.updatedConversationCount = if let noted {
                        noted.updatedConversations ?? 0
                    } else {
                        max(result.conversationsMigrated, result.state.completedConversations.count)
                    }
                }
                applyStateSnapshot(result.state, for: area, in: gen)
            }
            await SmallFilesCoordinator.shared.reloadNow()
            if let reconciler {
                await reconciler.drain()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }

            let recoveredIds = previouslyFailedConvIds.subtracting(result.state.failedConversationIds)
            await MainActor.run {
                for recoveredLowerId in recoveredIds {
                    for existingId in ConversationManager.shared.conversations.value.keys
                        where existingId.lowercased() == recoveredLowerId
                    {
                        ConversationSessionManager.shared.invalidateSession(for: existingId)
                    }
                    ConversationSessionManager.shared.invalidateSession(for: recoveredLowerId)
                }
                ConversationManager.shared.scanAll()
                DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
            }
            if !result.stoppedEarly {
                closeLegacyReaderIfMigrationComplete(result.state, for: area)
                let doneCount = state.withLock { $0.updatedConversationCount }
                publishProgress(MigrationProgress(
                    phase: .completed,
                    completed: doneCount,
                    total: doneCount,
                    failedCount: result.state.failedItems.count,
                ), in: gen)
            }
            return result
        }
    }

    // MARK: Set-Aside Databases

    /// Adds the conversations of a database 5.x set aside that are not here. Not part of the migration: nothing of it is
    /// recorded, so what is known about the 5.x database in use stays true, and after an interruption the person starts again.
    func addMissingConversations(from reader: LegacySQLiteReader) async throws -> SetAsideDatabaseImporter.Result {
        while true {
            try Task.checkCancellation()
            await waitForBackgroundMigration()
            let catchUp = state.withLock { $0.backgroundLegacyCatchUpTask }
            _ = await catchUp?.value
            let result = try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] () -> SetAsideDatabaseImporter.Result? in
                guard let run = beginRunUnlessMigrating() else { return nil }
                defer { endRun(run) }
                return try await addMissingConversationsInTurn(from: reader)
            }
            if let result { return result }
        }
    }

    private func addMissingConversationsInTurn(from reader: LegacySQLiteReader) async throws -> SetAsideDatabaseImporter.Result {
        _ = try await resolveActiveAreaForAction()
        // The account may change before the app is told, and that is only handled after this turn: the rest would go to the other one.
        guard let area = FDConvDataArea.activeArea, FDConvDataArea.isStillCurrent(area) else { throw LegacyDataCleanupError.iCloudUnavailable }
        if case let .readOnly(version) = area.access {
            throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
        }
        let reconciler = ConversationManager.shared.files.activeReconciler
        await waitForFirstListing(by: reconciler)
        // What only iCloud has would be there twice.
        guard let onlyInICloud = area.kind == .iCloud ? shortIdsOnlyInICloud() : [] else { throw LegacyDataCleanupError.iCloudUnavailable }

        let migrationState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        let database = oldDatabase(AppEnvironment.current.legacyDatabase, for: area)
        var leavesOut: Set<String> = []
        do {
            leavesOut = try Set(database.legacyAllConversationSummaries().map { $0.objectId.lowercased() })
            if migrationState.matchesAreaIdentity(area.identity) { leavesOut.subtract(migrationState.completedConversations.keys) }
        } catch {
            Logger.app.errorFile("[SetAside] cannot read what is still to be moved: \(error.logCode)")
        }
        closeLegacyReaderIfMigrationComplete(migrationState, for: area)

        let importer = await SetAsideDatabaseImporter(
            reader: reader,
            area: area,
            localModels: MainActor.run { FDConvSession.localModelNames() },
            leavesOut: leavesOut,
            onlyInICloud: onlyInICloud,
            reconciler: reconciler,
            checkArea: { guard FDConvDataArea.isStillCurrent(area) else { throw LegacyDataCleanupError.iCloudUnavailable } },
        )
        let outcome: Result<SetAsideDatabaseImporter.Result, Error>
        do { outcome = try await .success(importer.run()) } catch { outcome = .failure(error) }
        // Also after an error: what was added until then is there.
        if let reconciler {
            await reconciler.drain()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
        await MainActor.run {
            ConversationManager.shared.scanAll()
            DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
        }
        return try outcome.get()
    }

    // MARK: Root Switching, Deletion & Maintenance Coordination

    /// Stops any active launch or background migration pass and waits for it to exit cleanly before a data-area switch.
    /// `isQuiet`: for a run nobody is to see.
    func stopAndWait(isQuiet: Bool = false) async {
        let (generation, launchTask, bgTask, legacyCatchUpTask, pausedGate, confirmGate) = state.withLock {
            s -> (
                Int,
                Task<Void, Never>?,
                Task<MigrationRunResult?, Never>?,
                Task<BackgroundLegacyPullOutcome, Never>?,
                CheckedContinuation<Void, Never>?,
                CheckedContinuation<Void, Never>?,
            ) in
            s.generation += 1
            s.waitingForFirstUpgradeConfirmation = false
            let lt = s.launchTask
            let bt = s.backgroundTask
            let lct = s.backgroundLegacyCatchUpTask
            let gate = s.pausePhase2Gate
            let confirm = s.firstUpgradeConfirmationGate
            s.launchTask = nil
            s.backgroundTask = nil
            s.backgroundLegacyCatchUpTask = nil
            s.pausePhase2Gate = nil
            s.firstUpgradeConfirmationGate = nil
            return (s.generation, lt, bt, lct, gate, confirm)
        }
        confirmGate?.resume()
        pausedGate?.resume()
        launchTask?.cancel()
        bgTask?.cancel()
        legacyCatchUpTask?.cancel()
        await launchTask?.value
        _ = await bgTask?.value
        _ = await legacyCatchUpTask?.value
        guard !isQuiet else { return }
        publishProgress(MigrationProgress(phase: .idle, completed: 0, total: 0, failedCount: failedItems.value.count), in: generation)
    }

    /// Called by `DataAreaSwitchCoordinator.activateArea(_:)` after switching to a new active data area.
    func handleActiveAreaChanged(to area: any DataArea) {
        let (started, gen) = state.withLock { s -> (Bool, Int) in
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.generation += 1
            s.waitsForDownload = false
            s.downloadedBefore = []
            return (s.isStarted, s.generation)
        }
        endSession(unlessIn: area)
        adoptPulledHistories(for: area)
        let diskState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        if started {
            applyStateSnapshot(diskState, for: area, in: gen)
            guard !waitsForFirstUpgrade(into: area, diskState, generation: gen) else { return }
            startBackgroundMigrationIfNeeded(for: area, generation: gen)
        } else if diskState.matchesAreaIdentity(area.identity) {
            applyStateSnapshot(diskState, for: area, in: gen)
        } else {
            state.withLock { s in
                guard s.isCurrent(gen) else { return }
                s.activeMigrationState = nil
                publishLocked(s, failedItems: [])
            }
        }
    }

    /// Removes one item from `failedItems` (for example when the user deletes a failed conversation).
    func clearFailedItem(kind: MigrationItemKind, id: String, for area: (any DataArea)? = nil) {
        guard let targetArea = area ?? currentActiveArea() else { return }
        let failKey = MigrationState.failureKey(kind: kind, id: id)
        let stateURL = MigrationStateStore.fileURL(for: targetArea)
        let shouldUpdate = state.withLock { s -> Bool in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(targetArea.identity)
            else { return false }
            return migrationState.failedItems[failKey] != nil
        }
        guard shouldUpdate else { return }
        DataAreaQueue.shared.enqueue { [weak self] in
            if let updated = try? MigrationStateStore.update(at: stateURL, { $0.failedItems.removeValue(forKey: failKey) }) {
                self?.applyStateSnapshot(updated, for: targetArea)
            }
        }
    }

    /// Ends the legacy pull for good before `DataMaintenance.eraseAllData()` erases anything: conversations that exist only
    /// in the previous iCloud history are not known here, so they get no deletion marker and a later pull would bring them
    /// back. Throws when that cannot be saved; nothing is erased then. Returns what takes that back: it is read again from its
    /// beginning then.
    func endLegacyPullBeforeEraseOnQueue(for area: any DataArea) throws -> () -> Void {
        let stateURL = MigrationStateStore.fileURL(for: area), sessionURL = MigrationSessionStore.fileURL(for: area)
        let previous = MigrationStateStore.read(from: stateURL)
        // First: one that goes on at the next launch would read everything back.
        let (session, moved) = state.withLock { s in
            defer {
                s.session = nil
                s.movedBeforeSession = nil
            }
            return (s.session, s.movedBeforeSession)
        }
        let takeBack = { [self] in
            state.withLock {
                $0.session = session
                $0.movedBeforeSession = moved
            }
            do {
                try MigrationSessionStore.save(session?.areaIdentity.isEmpty == true ? nil : session, to: sessionURL)
                try MigrationStateStore.update(at: stateURL) { $0 = previous }
            } catch {
                Logger.syncEngine.errorFile("[MigrationPull] nothing was erased, but the previous iCloud is not read any more: \(error.logCode)")
            }
        }
        do {
            try MigrationSessionStore.save(nil, to: sessionURL)
            let account = LegacyPullStage.account(besideStateFile: stateURL)
            try MigrationStateStore.update(at: stateURL) { state in
                state.prepareForAreaIdentity(area.identity)
                state.completeLegacyPull(account: account, atMs: ConversationTimestamp.milliseconds(of: Date()))
            }
        } catch {
            takeBack()
            throw error
        }
        LegacyPullStage.discard(besideStateFile: stateURL)
        Logger.syncEngine.infoFile("[MigrationPull] ended: all data is being erased")
        return takeBack
    }

    /// Marks migration completed and clears all `failedItems` for `area` after `DataMaintenance.eraseAllData()` writes
    /// deletion markers for every legacy DB item, closing temporary read-only overlays immediately (Ato 5824 M4).
    func markMigrationCompletedAfterEraseOnQueue(for area: any DataArea) {
        state.withLock { s in
            s.session = nil
            // Nobody is to read the old iCloud history any more.
            s.legacyCloudPullDeferred = false
        }
        let stateURL = MigrationStateStore.fileURL(for: area)
        if let updated = try? MigrationStateStore.update(at: stateURL, { state in
            state.prepareForAreaIdentity(area.identity)
            state.smallFilesCompleted = true
            state.conversationsCompleted = true
            state.failedItems.removeAll()
        }) {
            applyStateSnapshot(updated, for: area)
        } else {
            var fallback = MigrationState()
            fallback.targetAreaIdentity = area.identity
            fallback.smallFilesCompleted = true
            fallback.conversationsCompleted = true
            fallback.legacyPullCompletedOnce = true
            applyStateSnapshot(fallback, for: area)
        }
        AppEnvironment.current.legacyDatabase.close()
        publishProgress(MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: 0))
        letOldDataMove(.notNeeded)
    }

    /// Resets coordinator state and test hooks back to production defaults (tests).
    func resetForTesting() async {
        await stopAndWait()
        state.withLock { s in
            // What is still about to start belongs to the time before.
            let generation = s.generation
            s = State()
            s.generation = generation
        }
        oldDatabaseKnowledge.withLock { $0 = OldDatabaseKnowledge() }
        firstUpgradeHold.withLockUnchecked { $0 = (false, []) }
        await MainActor.run {
            progress.send(MigrationProgress())
            failedItems.send([])
            launchDecision.send(.notNeeded)
            uiSnapshot.send(MigrationFlowSnapshot())
        }
    }

    // MARK: Internals

    private func isCurrentGeneration(_ token: Int) -> Bool {
        state.withLock { $0.generation == token }
    }

    private func currentActiveArea() -> (any DataArea)? {
        if let area = SmallFilesCoordinator.shared.activeArea { return area }
        if let area = FDConvDataArea.activeArea { return area }
        if let root = FDConvSession.packageRootWithoutWaiting() {
            return DataAreaRegistry.area(containing: root)
        }
        return nil
    }

    private func resolveActiveAreaForAction() async throws -> any DataArea {
        if let area = currentActiveArea() { return area }
        return try await DataAreaQueue.shared.perform {
            try FDConvDataArea.prepare().area
        }
    }

    /// `mayRest`: not in a run that holds the gate, where the person waits for the end of it and the sidebar stands still.
    private func makeOrchestrator(
        area: any DataArea,
        secretStore: SecretStore,
        localModels: [String: String],
        reconciler: ConversationIndexReconciler?,
        publishProgress shouldPublishProgress: Bool,
        isQuiet: Bool = false,
        mayRest: Bool = true,
        readsDatabase: Bool = true,
        didRead: (@Sendable (Int) -> Void)? = nil,
        generation: Int,
    ) -> DataAreaMigrationOrchestrator {
        let puller = state.withLock { $0.cloudPullerFactory() }
        let beforeItem = state.withLock { $0.beforeItemHook }
        let itemFailure = state.withLock { $0.itemFailureHook }
        let expectedRootPath = area.rootURL.standardizedFileURL.path
        let migrationStateURL = MigrationStateStore.fileURL(for: area)
        let currentAreaIdentity: @Sendable () -> String = {
            guard let liveArea = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea else {
                return DataAreaRegistry.area(containing: area.rootURL)?.identity ?? ""
            }
            // Detect both identity changes (account switch / sign-out) and root path switches.
            if liveArea.rootURL.standardizedFileURL.path != expectedRootPath {
                return liveArea.identity + "::" + liveArea.rootURL.standardizedFileURL.path
            }
            return liveArea.identity
        }
        let onPhase1Completed: @Sendable (MigrationState) async -> Void = { [weak self] updatedState in
            guard let self, !isQuiet else { return }
            applyStateSnapshot(updatedState, for: area, in: generation)
        }
        // A conversation the migration turns into a deletion marker (for example one deleted on another 5.x device and
        // brought in by the legacy CloudKit pull after it was already migrated) leaves the list right away; the index
        // reconciler only updates its persisted index. Recorded as deleted, not only removed: an index update of the item
        // before may still be on its way to the main thread with the conversation in it.
        let onConversationMigrated: @Sendable (String, URL?) -> Void = { [weak self] id, packageURL in
            guard packageURL == nil else {
                if !isQuiet { self?.noteWrittenConversation(id, into: area) }
                return
            }
            ConversationManager.shared.files.deleted(id)
            // Nothing else does: the index does not tell of it, and those moved next look at their own rows only.
            DispatchQueue.main.async { ConversationManager.shared.showDeletion(of: id) }
        }
        let onLegacyPullEnded: @Sendable (LegacyPullEndOutcome) -> Void = { [weak self] outcome in
            guard let self, !isQuiet else { return }
            handleLegacyPullEnded(outcome, in: generation)
        }
        let onProgress: (@Sendable (MigrationProgress) -> Void)?
        let publishes = shouldPublishProgress && !isQuiet
        if publishes || didRead != nil {
            onProgress = { [weak self] update in
                if update.phase == .pullingLegacyCloud, update.completed > 0 { didRead?(update.completed) }
                // It is over only when its result is in place: whoever runs it says so then.
                guard let self, publishes, update.phase != .completed else { return }
                publishProgress(update, in: generation)
            }
        } else {
            onProgress = nil
        }
        // What it could not do before, on a locked device for example, it may do now.
        if readsDatabase { AppEnvironment.current.legacyDatabase.forgetError() }
        return DataAreaMigrationOrchestrator(
            legacyReader: readsDatabase ? oldDatabase(AppEnvironment.current.legacyDatabase, movingInto: area) : Self.noOldDatabase,
            area: area,
            migrationStateURL: migrationStateURL,
            secretStore: secretStore,
            localModels: localModels,
            cloudPuller: puller,
            reconciler: reconciler,
            currentAreaIdentity: currentAreaIdentity,
            onPhase1Completed: onPhase1Completed,
            onProgress: onProgress,
            onConversationMigrated: onConversationMigrated,
            onLegacyPullEnded: onLegacyPullEnded,
            onLookedForLostConversations: { [weak self] in await self?.noteLookedForLostConversations() },
            betweenConversations: { [weak self] in if mayRest { await self?.rest(after: $0) } },
            beforeItem: beforeItem,
            itemFailureHook: itemFailure,
            shortIdsNotDownloaded: { [weak self] in self?.shortIdsOnlyInICloud() },
        )
    }

    /// Nil while the index is made again, and before iCloud has listed its packages: nobody knows what only iCloud has then.
    private func shortIdsOnlyInICloud() -> Set<String>? {
        let files = ConversationManager.shared.files
        guard let index = files.activeIndex, !index.needsFullRebuild, files.activeReconciler?.hasListed == true else { return nil }
        return files.shortIdsNotDownloaded
    }

    /// Releases the read-only legacy SQLite handle and any temporary WAL snapshot once Phase 1 & Phase 2 finish
    /// cleanly with zero remaining failed items.
    private func closeLegacyReaderIfMigrationComplete(_ migrationState: MigrationState, for area: any DataArea) {
        guard migrationState.matchesAreaIdentity(area.identity),
              migrationState.smallFilesCompleted,
              migrationState.conversationsCompleted,
              migrationState.failedItems.isEmpty
        else { return }
        AppEnvironment.current.legacyDatabase.close()
    }

    /// `generation`: of the launch or run that asks for it; nil for what holds whatever runs. Nothing of an earlier one is taken
    /// over or shown any more.
    private func applyStateSnapshot(_ migrationState: MigrationState, for area: any DataArea, in generation: Int? = nil) {
        let sortedFailures = migrationState.failedItems.values.sorted { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.title != rhs.title { return lhs.title < rhs.title }
            return lhs.id < rhs.id
        }
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.isAreaReadOnly = area.access.isReadOnly
            s.activeMigrationState = migrationState
            if !s.isReimportMode, migrationState.matchesAreaIdentity(area.identity) {
                s.updatedConversationCount = max(s.updatedConversationCount, migrationState.completedConversations.count)
            }
            publishLocked(s, failedItems: sortedFailures)
        }
    }

    private func publishProgress(_ update: MigrationProgress, in generation: Int? = nil) {
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            var update = update
            if update.phase == .pullingLegacyCloud {
                s.showsLegacyCloudStep = true
                // While a pull that goes on asks iCloud who is signed in, the number is not known yet: it stays as it was.
                if update.completed > 0 { s.legacyRecordsRead = update.completed }
                update.completed = s.legacyRecordsRead
            }
            s.latestProgress = update
            if update.phase == .conversations, update.completed > s.updatedConversationCount {
                s.updatedConversationCount = update.completed
            }
            publishLocked(s, progress: update)
        }
    }

    /// With the lock held, so that it reaches the main thread in the order it came about.
    private func publishLocked(_ s: State, progress update: MigrationProgress? = nil, failedItems items: [MigrationFailureRecord]? = nil) {
        let snapshot = buildFlowSnapshotLocked(s)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let update, progress.value != update { progress.send(update) }
            if let items, failedItems.value != items { failedItems.send(items) }
            if uiSnapshot.value != snapshot { uiSnapshot.send(snapshot) }
        }
    }

    /// Records how the legacy CloudKit pull of the current run ended so the progress page shows the steps in order:
    /// the conversation step stays pending while the pull runs and turns to running for the pulled conversations next.
    private func handleLegacyPullEnded(_ outcome: LegacyPullEndOutcome, in generation: Int) {
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            switch outcome {
            case .completed:
                s.legacyRecordsRead = 0
                s.legacyPullSucceededThisRun = true
                s.hadMovedDeviceAtPull = s.activeMigrationState?.hasGoneThroughDevice ?? false
                s.legacyCloudPullDeferred = false
            case .deferred:
                s.legacyPullSucceededThisRun = false
                s.legacyCloudPullDeferred = true
            case .skipped:
                break
            }
            publishLocked(s)
        }
    }

    private func publishStoppedAfterError(in generation: Int? = nil) {
        let currentFailed = state.withLock { $0.activeMigrationState?.failedItems.count ?? 0 }
        publishProgress(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: currentFailed), in: generation)
    }

    private func publishLaunchDecision(_ decision: MigrationLaunchDecision, in generation: Int? = nil) {
        state.withLock { s in
            guard s.isCurrent(generation) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, launchDecision.value != decision else { return }
                launchDecision.send(decision)
            }
        }
    }

    private func buildFlowSnapshotLocked(_ s: State) -> MigrationFlowSnapshot {
        let activeState = s.activeMigrationState
        let matchesActiveArea = s.activeAreaIdentity.map { activeState?.matchesAreaIdentity($0) ?? false } ?? false
        // "Migrate Data" goes through it again, whatever an earlier migration did.
        let goesOn = s.session.map { $0.isRequested && !$0.isFinished } ?? false
        let goesThroughDevice = goesOn && s.session?.lookedForLostConversations != true && !s.movesOnlyHistory
        let smallFilesDone = matchesActiveArea && (activeState?.smallFilesCompleted ?? false)
        let conversationsDone = matchesActiveArea && (activeState?.conversationsCompleted ?? false) && !goesThroughDevice
        let failures = matchesActiveArea ? Array(activeState?.failedItems.values ?? [:].values) : []
        let smallFailed = failures.filter { $0.kind != .conversation }.count
        let failedConversations = failures.filter { $0.kind == .conversation }
        // With one of which nobody knows from where it is, only how many failed is said.
        let areSidesKnown = failedConversations.allSatisfy { $0.isOnlyInLegacyHistory != nil }
        let failedInHistory = areSidesKnown ? failedConversations.filter { $0.isOnlyInLegacyHistory == true }.count : 0
        let totalFailed = max(failures.count, s.latestProgress.failedCount)
        let isPullPending = activeState?.pendingLegacyCloudPull == true && !s.legacyPullSucceededThisRun
        // While something runs it waits for its turn, until iCloud was asked and could not be reached.
        let deferred = s.legacyCloudPullDeferred
            || isPullPending && !s.latestProgress.isMigrating && activeState?.hasUnreadLegacyHistory == true
        // One that stopped has not moved what was read.
        let pullCompleted = s.legacyPullSucceededThisRun && s.latestProgress.phase != .stopped
            || ((activeState?.legacyPullCompletedOnce ?? false) && !deferred && !isPullPending && !goesOn)
        // It was read when only single items of it are left.
        let wasHistoryRead = s.legacyPullSucceededThisRun || activeState?.legacyPullCompletedOnce == true
            || activeState?.legacyPullBlockedItems != nil
        return MigrationFlowSnapshot(
            progress: s.latestProgress,
            smallFilesCompleted: smallFilesDone,
            conversationsCompleted: conversationsDone,
            showsLegacyCloudStep: s.showsLegacyCloudStep || s.isReimportMode || deferred || isPullPending,
            legacyCloudPullDeferred: deferred,
            isHistoryUnread: deferred && activeState?.hasUnreadLegacyHistory == true,
            legacyCloudPullCompleted: pullCompleted,
            isHistoryLeftOut: s.latestProgress.phase == .completed && !deferred && !wasHistoryRead,
            // Not how many are done: that counts deleted ones, too, and those of earlier migrations.
            updatedConversationCount: s.session.map { $0.updatedConversations ?? 0 } ?? s.updatedConversationCount,
            smallFileFailedCount: smallFailed,
            conversationFailedCount: failedConversations.count - failedInHistory,
            totalFailedCount: totalFailed,
            isReimportMode: s.isReimportMode,
            isUnfinished: s.session?.isFinished == false,
            isWaitingForDownload: s.waitsForDownload && s.session?.isFinished == false,
            deviceConversationCount: matchesActiveArea ? activeState?.deviceConversationCount : nil,
            addedConversationCount: matchesActiveArea ? activeState?.addedConversationCount : nil,
            deletedConversationCount: matchesActiveArea ? activeState?.deletedConversationCount ?? 0 : 0,
            deviceConversationTotal: matchesActiveArea && areSidesKnown ? activeState?.deviceConversationTotal : nil,
            addedConversationTotal: matchesActiveArea && areSidesKnown ? activeState?.addedConversationTotal : nil,
            addedConversationFailedCount: failedInHistory,
            isMovingPulledHistory: s.latestProgress.isMigrating
                && (s.movesOnlyHistory || s.legacyPullSucceededThisRun && s.hadMovedDeviceAtPull),
            isDeviceGoneThrough: matchesActiveArea && activeState?.hasGoneThroughDevice == true && !goesThroughDevice,
            isFirstUpgrade: s.firstUpgradeConfirmed && !s.isReimportMode,
            isAreaReadOnly: s.isAreaReadOnly,
            oldDatabaseDamage: matchesActiveArea ? activeState?.oldDatabaseDamage : nil,
        )
    }

}

private extension DataAreaMigrationOrchestrator.Configuration {
    /// "Migrate Data": the old iCloud history is checked again, and whatever is missing without having been deleted in the app
    /// is made again (`bringsBack`). Besides this only "Retry" in its session asks for the latter.
    mutating func goThroughEverything(bringsBack: Bool) {
        forceLegacyCloudPull = true
        includeExhaustedRetries = true
        skipLegacyCloudPull = false
        restoresLostConversations = bringsBack
    }
}
