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
        !deferred && !result.stoppedEarly && result.legacyPullCompleted
            && result.smallFilesFailed + result.smallFilesDeferredNotDownloaded == 0
            && result.conversationsFailed + result.conversationsDeferredNotDownloaded == 0
            && result.state.failedItems.isEmpty
            && result.state.legacyPullBlockedItems?.isEmpty != false
            && (result.state.legacyPullSkippedRecords ?? 0) == 0
    }
}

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
    var legacyCloudPullCompleted: Bool
    var updatedConversationCount: Int
    var smallFileFailedCount: Int
    var conversationFailedCount: Int
    var totalFailedCount: Int
    var isReimportMode: Bool

    init(
        progress: MigrationProgress = MigrationProgress(),
        smallFilesCompleted: Bool = false,
        conversationsCompleted: Bool = false,
        showsLegacyCloudStep: Bool = false,
        legacyCloudPullDeferred: Bool = false,
        legacyCloudPullCompleted: Bool = false,
        updatedConversationCount: Int = 0,
        smallFileFailedCount: Int = 0,
        conversationFailedCount: Int = 0,
        totalFailedCount: Int = 0,
        isReimportMode: Bool = false,
    ) {
        self.progress = progress
        self.smallFilesCompleted = smallFilesCompleted
        self.conversationsCompleted = conversationsCompleted
        self.showsLegacyCloudStep = showsLegacyCloudStep
        self.legacyCloudPullDeferred = legacyCloudPullDeferred
        self.legacyCloudPullCompleted = legacyCloudPullCompleted
        self.updatedConversationCount = updatedConversationCount
        self.smallFileFailedCount = smallFileFailedCount
        self.conversationFailedCount = conversationFailedCount
        self.totalFailedCount = totalFailedCount
        self.isReimportMode = isReimportMode
    }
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

    private struct State {
        var isStarted = false
        var generation = 0
        var activeAreaIdentity: String?
        var activeAreaRootPath: String?
        var activeMigrationState: MigrationState?
        /// As it was when the data area was opened, for what is asked before the launch applies it.
        var openedMigrationState: MigrationState?
        var launchTask: Task<Void, Never>?
        var backgroundTask: Task<MigrationRunResult?, Never>?
        var backgroundLegacyCatchUpTask: Task<BackgroundLegacyPullOutcome, Never>?
        var isBackgroundMigrationRunning = false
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
        var updatedConversationCount = 0
        var isReimportMode = false
        /// That the old iCloud history was read already is noted, but could not be taken over.
        var holdsLegacyPull = false

        func migrationState(for area: any DataArea) -> MigrationState? {
            [activeMigrationState, openedMigrationState].compactMap(\.self).first { $0.matchesAreaIdentity(area.identity) }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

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
            Logger.app.errorFile("[Migration] what is known about the old database cannot be read, it is left alone: \(error)")
            return true
        }
        let isFinished = if record.isErased == true {
            true
        } else if record.ownerIdentity == nil {
            false
        } else if let area, area.kind == .iCloud {
            !record.isOwned(byArea: area.identity, token: accountToken(of: area))
        } else {
            // This device has the data of the account it is signed in to when sync was turned off, and otherwise only what
            // was made while no account was there.
            isSyncEnabled || !record.isOwned(byArea: nil, token: FDConvDataArea.accountToken)
        }
        if let area {
            oldDatabaseKnowledge.withLock { known in
                guard known.record == record else { return }
                known.answer = (area: area.identity, isSyncEnabled: isSyncEnabled, isFinished: isFinished)
            }
        }
        return isFinished
    }

    /// The iCloud account may be another one, or none, with the same data area still in use.
    func accountMayHaveChanged() {
        oldDatabaseKnowledge.withLock { $0.answer = nil }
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
            Logger.app.errorFile("[Migration] cannot record whose the old database is: \(error)")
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

    /// `DataMaintenance.eraseAllData()` erased everything: what the old database still holds comes back nowhere, although
    /// only the deletion markers of an iCloud data area say what was deleted. Returns what takes that back.
    func markOldDatabaseErasedOnQueue(for area: any DataArea) throws -> () -> Void {
        guard AppEnvironment.current.legacyDatabase.hasLegacyDatabase, !isOldDatabaseFinished(for: area) else { return {} }
        let fingerprint = OldDatabaseFingerprint(databaseAt: AppEnvironment.current.legacyDatabase.databaseLocation)
        var found = OldDatabaseRecord()
        try updateOldDatabaseRecord(for: area) { record in
            found = record
            record.isErased = true
            record.erasedArea = area.identity
            record.moved = fingerprint
        }
        let previous = found
        return { [self] in
            do {
                try updateOldDatabaseRecord(for: area) { $0 = previous }
            } catch {
                Logger.app.errorFile("[Migration] nothing was erased, but the old database still counts as erased: \(error)")
            }
        }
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
            Logger.app.errorFile("[Migration] cannot take over that the old iCloud history was read, it is not read now: \(error)")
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
    /// with no marker that says so. `notDownloaded` are the short ids of the packages only iCloud has.
    func conversationsDeletedSinceMoved(in area: any DataArea, notDownloaded: Set<String>) -> [String: Int64] {
        let moved = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).completedConversations(inArea: area.identity)
        guard let deleted = FDConvStore.idsWithoutPackage(Set(moved.keys), root: area.conversationsURL) else { return [:] }
        return moved.filter { deleted.contains($0.key) && !notDownloaded.contains(ConversationPackage.shortId($0.key)) }
    }

    /// They count as moved into `area`, too, where the migration would make them again.
    func leaveOut(_ deleted: [String: Int64], of area: any DataArea) {
        guard !deleted.isEmpty else { return }
        do {
            let updated = try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { state in
                state.prepareForAreaIdentity(area.identity)
                state.completedConversations.merge(deleted, uniquingKeysWith: max)
            }
            state.withLock { $0.openedMigrationState = updated }
        } catch {
            Logger.app.errorFile("[Migration] \(deleted.count) deleted conversations may be made again: \(error)")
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
    /// - Clean install (no legacy `Objects.db`), read-only area, or already-migrated area -> `.notNeeded`.
    /// - First-time upgrade with no checkpoint progress yet -> `.intro` (Page 1).
    /// - Interrupted upgrade with existing checkpoint progress for this area -> `.resumeProgress` (Page 2 directly).
    static func evaluateLaunchDecision(
        hasLegacyDatabase: Bool,
        isAreaReadOnly: Bool,
        areaIdentity: String,
        state: MigrationState,
    ) -> MigrationLaunchDecision {
        guard hasLegacyDatabase, !isAreaReadOnly else {
            return .notNeeded
        }
        let matchesArea = state.matchesAreaIdentity(areaIdentity)
        if matchesArea, state.smallFilesCompleted, state.conversationsCompleted {
            return .notNeeded
        }
        let hasCheckpointProgress = matchesArea && (
            state.smallFilesCompleted
                || state.conversationsCompleted
                || !state.completedSmallFiles.isEmpty
                || !state.completedConversations.isEmpty
                || !state.failedItems.isEmpty
                || state.pendingLegacyCloudPull
                || state.legacyPullCompletedOnce
        )
        return hasCheckpointProgress ? .resumeProgress : .intro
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

    /// Releases the interactive first-upgrade gate after the user taps "Continue" on `MigrationIntroPage`.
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
        cont?.resume()
    }

    /// Immediately updates the UI snapshot into pulling state before Settings opens `MigrationFlow(.reimport)`
    /// so Page 2 never flashes a stale `.completed` state while awaiting the serialized coordinator gate.
    func prepareForReimport() {
        let snapshot = state.withLock { s -> MigrationFlowSnapshot in
            let currentFailed = s.activeMigrationState?.failedItems.count ?? 0
            s.isReimportMode = true
            s.showsLegacyCloudStep = true
            s.legacyCloudPullDeferred = false
            s.legacyPullSucceededThisRun = false
            s.updatedConversationCount = 0
            s.latestProgress = MigrationProgress(phase: .pullingLegacyCloud, completed: 0, total: 0, failedCount: currentFailed)
            return buildFlowSnapshotLocked(s)
        }
        publishFlowSnapshot(snapshot)
    }

    /// Immediately transitions the UI snapshot into active updating state when the user taps retry in `MigrationFlow`.
    func prepareForRetry(isReimport: Bool) {
        let snapshot = state.withLock { s -> MigrationFlowSnapshot in
            let currentFailed = s.activeMigrationState?.failedItems.count ?? 0
            let phase: MigrationProgress.Phase = isReimport ? .pullingLegacyCloud : .smallFiles
            s.isReimportMode = isReimport
            if isReimport {
                s.showsLegacyCloudStep = true
                s.legacyCloudPullDeferred = false
            }
            s.legacyPullSucceededThisRun = false
            s.latestProgress = MigrationProgress(phase: phase, completed: 0, total: 0, failedCount: currentFailed)
            return buildFlowSnapshotLocked(s)
        }
        publishFlowSnapshot(snapshot)
    }

    /// Resumes or retries migration from `MigrationProgressPage` after a `.stopped` interruption.
    func retryFromFlow(isReimport: Bool) async {
        if isReimport {
            do {
                _ = try await reimportFromPreviousICloud()
            } catch {
                Logger.app.errorFile("[Migration] re-import retry failed: \(error)")
                publishStoppedAfterError()
            }
            return
        }
        startAtLaunch(awaitUserConfirmationOnFirstUpgrade: false)
    }

    // MARK: Launch Orchestration (Phase 1 -> Reveal List -> Background CloudKit Pull + Phase 2)

    /// Starts the 6.0 launch pipeline off the main thread (returns immediately):
    /// 1. Prepares the data area off-main and evaluates whether `MigrationFlow` should present (Page 1 or Page 2).
    /// 2. On interactive first upgrade (`awaitUserConfirmationOnFirstUpgrade == true` and decision `.intro`), pauses
    ///    before Phase 1 until `confirmFirstUpgradeMigration()` is called when the user taps "Continue".
    /// 3. Runs Phase 1 (small files + Keychain) and reloads `ModelManager` / `MCPService` / `ChatTemplateManager`
    ///    BEFORE revealing the conversation list (Ato question 4 item 1).
    /// 4. Reveals the conversation list via `ConversationManager.attachDataAreaForLaunch`.
    /// 5. Runs background read-only CloudKit pull (if needed) + Phase 2 conversations newest-to-oldest.
    func startAtLaunch(awaitUserConfirmationOnFirstUpgrade: Bool = false) {
        let listToken = ConversationManager.shared.files.startListing()
        let (gen, previousBg, previousLaunch, previousConfirmGate) = state.withLock {
            s -> (Int, Task<MigrationRunResult?, Never>?, Task<Void, Never>?, CheckedContinuation<Void, Never>?) in
            s.isStarted = true
            s.generation += 1
            s.isReimportMode = false
            s.legacyCloudPullDeferred = false
            s.legacyPullSucceededThisRun = false
            s.updatedConversationCount = 0
            s.waitingForFirstUpgradeConfirmation = false
            s.firstUpgradeConfirmed = false
            let oldBg = s.backgroundTask
            let oldLaunch = s.launchTask
            let oldConfirm = s.firstUpgradeConfirmationGate
            s.backgroundTask = nil
            s.launchTask = nil
            s.firstUpgradeConfirmationGate = nil
            return (s.generation, oldBg, oldLaunch, oldConfirm)
        }
        previousConfirmGate?.resume()
        previousBg?.cancel()
        previousLaunch?.cancel()
        publishLaunchDecision(.pending)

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

    /// Awaits completion of the launch pipeline (Phase 1 + SmallFiles reload + conversation list reveal).
    func waitForLaunchReady() async {
        let task = state.withLock { $0.launchTask }
        await task?.value
    }

    /// Awaits completion of both launch and any active background Phase 2 migration task.
    func waitForBackgroundMigration() async {
        await waitForLaunchReady()
        let bg = state.withLock { $0.backgroundTask }
        _ = await bg?.value
    }

    private func runLaunchPipeline(
        prepare: @escaping @Sendable () throws -> Void,
        listToken: Int,
        generation: Int,
        awaitUserConfirmationOnFirstUpgrade: Bool,
    ) async {
        do {
            try prepare()
        } catch {
            Logger.app.errorFile("[Migration] cannot open data area at launch: \(error)")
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
            publishLaunchDecision(.notNeeded)
            FDConvSession.removeDeletedPackages()
            await MainActor.run {
                ConversationManager.shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: listToken) {
                    ConversationManager.shared.scanAll()
                }
            }
            return
        }

        adoptPulledHistories(for: area)
        let stateURL = MigrationStateStore.fileURL(for: area)
        let initialState = MigrationStateStore.read(from: stateURL)
        let config = state.withLock { $0.configurationProvider() }
        let hasLegacyDatabase = state.withLock { $0.legacyDatabaseExistsProvider() } && !isOldDatabaseFinished(for: area)
        let decision = Self.evaluateLaunchDecision(
            hasLegacyDatabase: hasLegacyDatabase,
            isAreaReadOnly: area.access.isReadOnly,
            areaIdentity: area.identity,
            state: initialState,
        )
        let showsLegacyCloud = !config.skipLegacyCloudPull
            && (SyncSettings.isSyncEnabled || initialState.pendingLegacyCloudPull)
        state.withLock { s in
            s.showsLegacyCloudStep = showsLegacyCloud
            s.legacyCloudPullDeferred = initialState.pendingLegacyCloudPull
            s.updatedConversationCount = initialState.matchesAreaIdentity(area.identity) ? initialState.completedConversations.count : 0
        }
        applyStateSnapshot(initialState, for: area)
        publishLaunchDecision(decision)

        if awaitUserConfirmationOnFirstUpgrade, decision == .intro {
            await waitForFirstUpgradeConfirmation(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        }

        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        let secretStore = ModelManager.shared.secretStore

        // Phase 1: Migrate local small files FIRST (fast, local-only, never blocks on 60 s CloudKit network wait)
        // so default model and Keychain keys are ready BEFORE showing the conversation list (Ato Q4 item 1).
        let hasSecretFailures = !LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
        let needsPhase1 = !area.access.isReadOnly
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
            )
            do {
                let phase1Result = try await phase1Orchestrator.runPhase1SmallFilesOnly(configuration: config)
                applyStateSnapshot(phase1Result.state, for: area)
            } catch {
                Logger.app.errorFile("[Migration] Phase 1 small-file migration stopped: \(error)")
                applyStateSnapshot(MigrationStateStore.read(from: stateURL), for: area)
            }
        }

        guard isCurrentGeneration(generation) else { return }

        // Reload all three small-file managers BEFORE revealing the conversation list so default model & keys are live.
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

        // Start background CloudKit pull + Phase 2 (conversations newest-to-oldest).
        startBackgroundMigrationIfNeeded(for: area, generation: generation, phase1AlreadyRanThisLaunch: needsPhase1)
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

    /// Starts background CloudKit pull + Phase 2 migration for `area` if any work remains.
    private func startBackgroundMigrationIfNeeded(
        for area: any DataArea,
        generation: Int,
        phase1AlreadyRanThisLaunch: Bool = false,
    ) {
        guard !area.access.isReadOnly else { return }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let diskState = MigrationStateStore.read(from: stateURL)
        applyStateSnapshot(diskState, for: area)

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
        let needsWork = !diskState.matchesAreaIdentity(area.identity)
            || changes.smallFiles || changes.conversations
            || !diskState.smallFilesCompleted
            || !diskState.conversationsCompleted
            || hasRetriableConversations
            || hasRetriableSmallFiles
            || needsCatchUp
        if needsCatchUp {
            // Conversations were migrated earlier (for example on 6.0.0 builds 691/692) but the previous iCloud history
            // never finished pulling: pull it now and migrate what it brings, once per launch, automatically.
            Logger.app.infoFile("[Migration] previous iCloud history not merged yet; running catch-up pull and migration")
        }
        guard needsWork else {
            if !config.skipLegacyCloudPull, diskState.legacyPullCompletedOnce {
                Logger.syncEngine.infoFile(diskState.legacyPullSkippedLogLine)
            }
            closeLegacyReaderIfMigrationComplete(diskState, for: area)
            let doneCount = diskState.matchesAreaIdentity(area.identity) ? diskState.completedConversations.count : 0
            state.withLock { $0.updatedConversationCount = doneCount }
            publishProgress(MigrationProgress(
                phase: .completed,
                completed: doneCount,
                total: doneCount,
                failedCount: diskState.failedItems.count,
            ))
            return
        }

        let task = Task.detached(priority: .utility) { [weak self] () -> MigrationRunResult? in
            guard let self else { return nil }
            state.withLock { $0.isBackgroundMigrationRunning = true }
            defer { state.withLock { $0.isBackgroundMigrationRunning = false } }
            // Optionally pause before Phase 2 starts so unit tests can exercise mid-migration actions deterministically
            // after `waitForLaunchReady()` returns.
            await waitIfPausedBeforePhase2ForTesting(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return nil }
            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var runConfig = state.withLock { $0.configurationProvider() }
            if phase1AlreadyRanThisLaunch {
                runConfig.skipSmallFilesWhenNoPullChanges = true
            }
            let hasBlockedPullItems = diskState.legacyPullBlockedItems?.isEmpty == false
            if !SyncSettings.isSyncEnabled, !diskState.pendingLegacyCloudPull, !hasBlockedPullItems {
                runConfig.skipLegacyCloudPull = true
            }
            if state.withLock({ $0.holdsLegacyPull }) { runConfig.skipLegacyCloudPull = true }
            state.withLock { s in
                s.legacyPullSucceededThisRun = false
                s.showsLegacyCloudStep = !runConfig.skipLegacyCloudPull
                    && (SyncSettings.isSyncEnabled || diskState.pendingLegacyCloudPull || hasBlockedPullItems)
            }
            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
            )
            do {
                let result = try await orchestrator.run(configuration: runConfig)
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
                let updatedCount = max(result.conversationsMigrated, result.state.completedConversations.count)
                state.withLock { s in
                    s.legacyCloudPullDeferred = result.legacyPullDeferred || result.state.pendingLegacyCloudPull
                    s.updatedConversationCount = updatedCount
                }
                applyStateSnapshot(result.state, for: area)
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
                    ))
                }
                return result
            } catch {
                Logger.app.errorFile("[Migration] background migration ended with error: \(error)")
                let latest = MigrationStateStore.read(from: stateURL)
                applyStateSnapshot(latest, for: area)
                publishProgress(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: latest.failedItems.count))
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
              !state.withLock({ $0.holdsLegacyPull })
        else {
            return .skippedBusy
        }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let diskState = MigrationStateStore.read(from: stateURL)
        let configuredMaxAutoRetryAttempts = state.withLock { $0.configurationProvider().maxAutoRetryAttempts }
        guard Self.needsLegacyHistoryCatchUp(
            state: diskState,
            areaIdentity: area.identity,
            syncEnabled: true,
        ), !diskState.isLegacyPullWaitingForPerson(maxAutoRetryAttempts: configuredMaxAutoRetryAttempts) else {
            return .notNeeded
        }
        guard !Task.isCancelled else { return .stoppedEarly }

        let (acquired, generation) = state.withLock { s -> (Bool, Int) in
            guard !s.isBackgroundMigrationRunning, !s.isBackgroundLegacyCatchUpRunning else {
                return (false, s.generation)
            }
            s.isBackgroundLegacyCatchUpRunning = true
            return (true, s.generation)
        }
        guard acquired else { return .skippedBusy }

        let catchUpTask = Task.detached(priority: .utility) { [weak self] () -> BackgroundLegacyPullOutcome in
            guard let self else { return .stoppedEarly }
            defer {
                state.withLock { s in
                    s.isBackgroundLegacyCatchUpRunning = false
                    s.backgroundLegacyCatchUpTask = nil
                }
            }
            guard isCurrentGeneration(generation), !Task.isCancelled else { return .stoppedEarly }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            guard isCurrentGeneration(generation), !Task.isCancelled else { return .stoppedEarly }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var runConfig = state.withLock { $0.configurationProvider() }
            runConfig.legacyPullTimeout = max(1, min(runConfig.legacyPullTimeout, timeout))
            runConfig.skipSmallFilesWhenNoPullChanges = true
            runConfig.skipLegacyCloudPull = false

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: false,
            )
            do {
                let result = try await orchestrator.run(configuration: runConfig)
                guard isCurrentGeneration(generation) else { return .stoppedEarly }
                if let reconciler {
                    await reconciler.drain()
                }
                applyStateSnapshot(result.state, for: area)
                if result.legacyPullHadSmallFileChanges || result.smallFilesMigrated > 0 {
                    await SmallFilesCoordinator.shared.reloadNow()
                }
                if result.stoppedEarly || Task.isCancelled {
                    return .stoppedEarly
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
                Logger.app.errorFile("[BackgroundSync] legacy history catch-up failed: \(error)")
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
    /// been used since, here or on another device. False when something may be left that exists only in the old data.
    func moveOldDataBeforeDeletion() async throws -> Bool {
        let database = AppEnvironment.current.legacyDatabase
        // Not `hasLegacyDatabase`: the folder is gone when only the old iCloud data could not be deleted the last time.
        let hasDatabase = FileManager.default.fileExists(atPath: database.databaseLocation.path)
        guard hasDatabase || SyncSettings.isCloudSyncSupported else { return true }
        let area = try await resolveActiveAreaForAction()
        let recordURL = OldDatabaseRecordStore.fileURL(for: area)
        let record = try OldDatabaseRecordStore.read(from: recordURL)
        // After "Erase All Data" the old iCloud history would bring back what was erased, also into the data on this device: the
        // history is that of the account signed in now.
        let account = FDConvDataArea.accountToken.map(DataAreaChooser.identity(token:))
        let erasedArea = record?.isErased == true ? record?.erasedArea : nil
        if erasedArea == nil || ![area.identity, account].contains(erasedArea) {
            let stateURL = MigrationStateStore.fileURL(for: area)
            let wasPending = MigrationStateStore.read(from: stateURL).pendingLegacyCloudPull
            // It may still be open as it was before 5.x wrote to it.
            database.close()
            let outcome = try await reimportSerialized()
            if outcome.deferred, !wasPending {
                // Offline: nothing is due that was not before, and the next attempt reads the history again.
                let restored = try MigrationStateStore.update(at: stateURL) { $0.pendingLegacyCloudPull = false }
                state.withLock { $0.legacyCloudPullDeferred = false }
                applyStateSnapshot(restored, for: area)
            }
            guard outcome.isEverythingMoved,
                  LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
            else { return false }
        }
        guard hasDatabase else { return true }
        // Of another iCloud account's database nothing was moved just now: it must be as it was when that one had everything.
        guard let fingerprint = OldDatabaseFingerprint(databaseAt: database.databaseLocation) else { return false }
        return try OldDatabaseRecordStore.read(from: recordURL)?.moved == fingerprint
    }

    private func reimportSerialized() async throws -> DataAreaReimportOutcome {
        await stopAndWait()

        let area = try await resolveActiveAreaForAction()
        if case let .readOnly(version) = area.access {
            throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
        }

        let gen = state.withLock { s -> Int in
            s.isStarted = true
            s.generation += 1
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
        config.skipLegacyCloudPull = false

        let orchestrator = makeOrchestrator(
            area: area,
            secretStore: secretStore,
            localModels: localModels,
            reconciler: reconciler,
            publishProgress: true,
        )
        let result: MigrationRunResult
        do {
            result = try await orchestrator.run(configuration: config)
        } catch {
            publishStoppedAfterError()
            throw error
        }
        if isCurrentGeneration(gen) {
            state.withLock { s in
                s.legacyCloudPullDeferred = result.legacyPullDeferred
                s.updatedConversationCount = result.conversationsMigrated
            }
            applyStateSnapshot(result.state, for: area)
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
            publishProgress(MigrationProgress(
                phase: .completed,
                completed: result.conversationsMigrated,
                total: result.conversationsMigrated,
                failedCount: result.state.failedItems.count,
            ))
        }
        return DataAreaReimportOutcome(deferred: result.legacyPullDeferred, result: result)
    }

    /// Manually retries all failed items (ignoring the 3-attempt automatic cap; `includeExhaustedRetries: true`).
    /// Serialized through `DataAreaSwitchCoordinator` to prevent re-entrancy or races with area switches (Ato 5824 M2).
    @discardableResult
    func retryFailedItems() async throws -> MigrationRunResult {
        try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
            await stopAndWait()

            let area = try await resolveActiveAreaForAction()
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
            }

            let stateURL = MigrationStateStore.fileURL(for: area)
            let previouslyFailedConvIds = MigrationStateStore.read(from: stateURL).failedConversationIds

            let gen = state.withLock { s -> Int in
                s.isStarted = true
                s.generation += 1
                s.isReimportMode = false
                s.legacyPullSucceededThisRun = false
                return s.generation
            }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var config = state.withLock { $0.configurationProvider() }
            config.includeExhaustedRetries = true
            // The pulled part of a failed item is in the saved batches of the pull, not in `Objects.db`.
            let retryState = MigrationStateStore.read(from: stateURL)
            config.skipLegacyCloudPull = !retryState.pendingLegacyCloudPull && retryState.legacyPullBlockedItems?.isEmpty != false

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
            )
            let result: MigrationRunResult
            do {
                result = try await orchestrator.run(configuration: config)
            } catch {
                publishStoppedAfterError()
                throw error
            }
            if isCurrentGeneration(gen) {
                state.withLock { s in
                    s.legacyCloudPullDeferred = result.legacyPullDeferred || result.state.pendingLegacyCloudPull
                    s.updatedConversationCount = max(result.conversationsMigrated, result.state.completedConversations.count)
                }
                applyStateSnapshot(result.state, for: area)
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
                ))
            }
            return result
        }
    }

    // MARK: Root Switching, Deletion & Maintenance Coordination

    /// Stops any active launch or background migration pass and waits for it to exit cleanly before a data-area switch.
    func stopAndWait() async {
        let (launchTask, bgTask, legacyCatchUpTask, pausedGate, confirmGate) = state.withLock {
            s -> (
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
            return (lt, bt, lct, gate, confirm)
        }
        confirmGate?.resume()
        pausedGate?.resume()
        launchTask?.cancel()
        bgTask?.cancel()
        legacyCatchUpTask?.cancel()
        await launchTask?.value
        _ = await bgTask?.value
        _ = await legacyCatchUpTask?.value
        publishProgress(MigrationProgress(phase: .idle, completed: 0, total: 0, failedCount: failedItems.value.count))
    }

    /// Called by `DataAreaSwitchCoordinator.activateArea(_:)` after switching to a new active data area.
    func handleActiveAreaChanged(to area: any DataArea) {
        let (started, gen) = state.withLock { s -> (Bool, Int) in
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.generation += 1
            return (s.isStarted, s.generation)
        }
        adoptPulledHistories(for: area)
        let diskState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        if started {
            applyStateSnapshot(diskState, for: area)
            startBackgroundMigrationIfNeeded(for: area, generation: gen)
        } else if diskState.matchesAreaIdentity(area.identity) {
            applyStateSnapshot(diskState, for: area)
        } else {
            state.withLock { $0.activeMigrationState = nil }
            publishFailedItems([])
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
    /// back. Throws when that cannot be saved; nothing is erased then.
    func endLegacyPullBeforeEraseOnQueue(for area: any DataArea) throws {
        let stateURL = MigrationStateStore.fileURL(for: area)
        let account = LegacyPullStage.account(besideStateFile: stateURL)
        try MigrationStateStore.update(at: stateURL) { state in
            state.prepareForAreaIdentity(area.identity)
            state.completeLegacyPull(account: account, atMs: ConversationTimestamp.milliseconds(of: Date()))
        }
        LegacyPullStage.discard(besideStateFile: stateURL)
        Logger.syncEngine.infoFile("[MigrationPull] ended: all data is being erased")
    }

    /// Marks migration completed and clears all `failedItems` for `area` after `DataMaintenance.eraseAllData()` writes
    /// deletion markers for every legacy DB item, closing temporary read-only overlays immediately (Ato 5824 M4).
    func markMigrationCompletedAfterEraseOnQueue(for area: any DataArea) {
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
    }

    /// Resets coordinator state and test hooks back to production defaults (tests).
    func resetForTesting() async {
        await stopAndWait()
        state.withLock { s in
            s = State()
        }
        oldDatabaseKnowledge.withLock { $0 = OldDatabaseKnowledge() }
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

    private func makeOrchestrator(
        area: any DataArea,
        secretStore: SecretStore,
        localModels: [String: String],
        reconciler: ConversationIndexReconciler?,
        publishProgress shouldPublishProgress: Bool,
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
            guard let self else { return }
            applyStateSnapshot(updatedState, for: area)
        }
        // A conversation the migration turns into a deletion marker (for example one deleted on another 5.x device and
        // brought in by the legacy CloudKit pull after it was already migrated) leaves the list right away; the index
        // reconciler only updates its persisted index. Recorded as deleted, not only removed: an index update of the item
        // before may still be on its way to the main thread with the conversation in it.
        let onConversationMigrated: @Sendable (String, URL?) -> Void = { id, packageURL in
            guard packageURL == nil else { return }
            ConversationManager.shared.files.deleted(id)
        }
        let onLegacyPullEnded: @Sendable (LegacyPullEndOutcome) -> Void = { [weak self] outcome in
            guard let self else { return }
            handleLegacyPullEnded(outcome)
        }
        let onProgress: (@Sendable (MigrationProgress) -> Void)?
        if shouldPublishProgress {
            onProgress = { [weak self] update in
                guard let self else { return }
                publishProgress(update)
            }
        } else {
            onProgress = nil
        }
        return DataAreaMigrationOrchestrator(
            legacyReader: oldDatabase(AppEnvironment.current.legacyDatabase, movingInto: area),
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
            beforeItem: beforeItem,
            itemFailureHook: itemFailure,
        )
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

    private func applyStateSnapshot(_ migrationState: MigrationState, for area: any DataArea) {
        let sortedFailures = migrationState.failedItems.values.sorted { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.title != rhs.title { return lhs.title < rhs.title }
            return lhs.id < rhs.id
        }
        let snapshot = state.withLock { s -> MigrationFlowSnapshot in
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.activeMigrationState = migrationState
            if !s.isReimportMode, migrationState.matchesAreaIdentity(area.identity) {
                s.updatedConversationCount = max(s.updatedConversationCount, migrationState.completedConversations.count)
            }
            return buildFlowSnapshotLocked(s)
        }
        publishFailedItems(sortedFailures)
        publishFlowSnapshot(snapshot)
    }

    private func publishProgress(_ update: MigrationProgress) {
        let snapshot = state.withLock { s -> MigrationFlowSnapshot in
            s.latestProgress = update
            if update.phase == .pullingLegacyCloud {
                s.showsLegacyCloudStep = true
            }
            if update.phase == .conversations, update.completed > s.updatedConversationCount {
                s.updatedConversationCount = update.completed
            }
            return buildFlowSnapshotLocked(s)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if progress.value != update {
                progress.send(update)
            }
            if uiSnapshot.value != snapshot {
                uiSnapshot.send(snapshot)
            }
        }
    }

    /// Records how the legacy CloudKit pull of the current run ended so the progress page shows the steps in order:
    /// the conversation step stays pending while the pull runs and turns to running for the pulled conversations next.
    private func handleLegacyPullEnded(_ outcome: LegacyPullEndOutcome) {
        let snapshot = state.withLock { s -> MigrationFlowSnapshot in
            switch outcome {
            case .completed:
                s.legacyPullSucceededThisRun = true
                s.legacyCloudPullDeferred = false
            case .deferred:
                s.legacyPullSucceededThisRun = false
                s.legacyCloudPullDeferred = true
            case .skipped:
                break
            }
            return buildFlowSnapshotLocked(s)
        }
        publishFlowSnapshot(snapshot)
    }

    private func publishStoppedAfterError() {
        let currentFailed = state.withLock { $0.activeMigrationState?.failedItems.count ?? 0 }
        publishProgress(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: currentFailed))
    }

    private func publishLaunchDecision(_ decision: MigrationLaunchDecision) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if launchDecision.value != decision {
                launchDecision.send(decision)
            }
        }
    }

    private func publishFlowSnapshot(_ snapshot: MigrationFlowSnapshot) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if uiSnapshot.value != snapshot {
                uiSnapshot.send(snapshot)
            }
        }
    }

    private func buildFlowSnapshotLocked(_ s: State) -> MigrationFlowSnapshot {
        let activeState = s.activeMigrationState
        let matchesActiveArea = s.activeAreaIdentity.map { activeState?.matchesAreaIdentity($0) ?? false } ?? false
        let smallFilesDone = matchesActiveArea && (activeState?.smallFilesCompleted ?? false)
        let conversationsDone = matchesActiveArea && (activeState?.conversationsCompleted ?? false)
        let failures = matchesActiveArea ? Array(activeState?.failedItems.values ?? [:].values) : []
        let smallFailed = failures.filter { $0.kind != .conversation }.count
        let convFailed = failures.filter { $0.kind == .conversation }.count
        let totalFailed = max(failures.count, s.latestProgress.failedCount)
        let deferred = s.legacyCloudPullDeferred
            || ((activeState?.pendingLegacyCloudPull ?? false) && !s.legacyPullSucceededThisRun)
        let pullCompleted = s.legacyPullSucceededThisRun
            || ((activeState?.legacyPullCompletedOnce ?? false) && !deferred)
        return MigrationFlowSnapshot(
            progress: s.latestProgress,
            smallFilesCompleted: smallFilesDone,
            conversationsCompleted: conversationsDone,
            showsLegacyCloudStep: s.showsLegacyCloudStep || s.isReimportMode || deferred,
            legacyCloudPullDeferred: deferred,
            legacyCloudPullCompleted: pullCompleted,
            updatedConversationCount: s.updatedConversationCount,
            smallFileFailedCount: smallFailed,
            conversationFailedCount: convFailed,
            totalFailedCount: totalFailed,
            isReimportMode: s.isReimportMode,
        )
    }

    private func publishFailedItems(_ items: [MigrationFailureRecord]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if failedItems.value != items {
                failedItems.send(items)
            }
        }
    }
}
