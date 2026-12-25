import CloudKit
import Combine
import ConfigurableKit
import Foundation
@preconcurrency @testable import FlowDown
@testable import Storage
import Testing
import UIKit

/// Settings > Data: sync status footer text. Settings > Data > Maintenance: "Migrate Data" / "Delete Old Data"
/// visibility, and deleting the FlowDown 5.x data with fake file system and CloudKit dependencies.
@Suite(.serialized)
@MainActor
struct DataControlLegacyDataTests {
    private static let forbiddenDots = ["\u{00B7}", "\u{2022}", "\u{30FB}"]
    private static let adpSentence = "To keep your iCloud data end-to-end encrypted, turn on Advanced Data Protection for iCloud in system Settings."

    private static var isEnglish: Bool {
        Bundle.main.preferredLocalizations.first?.hasPrefix("en") ?? true
    }

    private static let completedSnapshot = MigrationFlowSnapshot(
        progress: MigrationProgress(phase: .completed, completed: 3, total: 3),
        smallFilesCompleted: true,
        conversationsCompleted: true,
        legacyCloudPullCompleted: true,
        updatedConversationCount: 3,
    )

    private static let areaIdentity = "test-area"

    /// `migration.json` after a fully finished upgrade: the previous iCloud history was pulled and merged.
    private static let completedState = MigrationState(
        targetAreaIdentity: areaIdentity,
        smallFilesCompleted: true,
        conversationsCompleted: true,
        pendingLegacyCloudPull: false,
        legacyPullCompletedOnce: true,
        completedConversations: ["a": 1],
    )

    private static let completedPersisted = LegacyDataCleanup.PersistedMigration(
        state: completedState,
        areaIdentity: areaIdentity,
        syncEnabled: true,
    )

    private static func fullyCompleted(
        _ snapshot: MigrationFlowSnapshot = DataControlLegacyDataTests.completedSnapshot,
        _ persisted: LegacyDataCleanup.PersistedMigration = DataControlLegacyDataTests.completedPersisted,
    ) -> Bool {
        LegacyDataCleanup.isMigrationFullyCompleted(snapshot, persisted: persisted)
    }

    // MARK: - Footer Text

    @Test
    func footerStartsWithTheSyncStatusSentence() {
        let synced = DataSyncFooterModel.footerText(migration: MigrationProgress(), status: .synced, transfer: .idle)
        #expect(synced.hasPrefix(String(localized: "Up to date with iCloud.")))

        let uploading = DataSyncFooterModel.statusSentence(
            migration: MigrationProgress(),
            status: .synced,
            transfer: DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 0),
        )
        let full = DataSyncFooterModel.statusSentence(migration: MigrationProgress(), status: .storageFull, transfer: .idle)
        let migrating = DataSyncFooterModel.statusSentence(
            migration: MigrationProgress(phase: .conversations, completed: 1, total: 3),
            status: .synced,
            transfer: .idle,
        )
        let off = DataSyncFooterModel.statusSentence(migration: MigrationProgress(), status: .syncOff, transfer: .idle)
        let downloadingFiles = DataSyncFooterModel.statusSentence(migration: MigrationProgress(), status: .downloading(count: 2), transfer: .idle)

        #expect(uploading == String(localized: "\(String(localized: "Uploading \(3) conversations"))."))
        #expect(full == String(localized: "\(String(localized: "iCloud storage is full"))."))
        #expect(off == DataAreaSyncStatus.syncOff.localizedDescription)
        #expect(downloadingFiles == DataAreaSyncStatus.downloading(count: 2).localizedDescription)
        if Self.isEnglish {
            #expect(synced.hasPrefix("Up to date with iCloud. \(Self.adpSentence)"))
            #expect(uploading == "Uploading 3 conversations.")
            #expect(full == "iCloud storage is full.")
            #expect(migrating == "Updating 1/3 conversations.")
            #expect(off == "Stored only on this device.")
        }

        for status: DataAreaSyncStatus in [.syncOff, .switching, .notSignedIn, .iCloudDriveDisabled, .readOnlyNewerFormat(version: 2), .storageFull, .downloading(count: 1), .synced] {
            let text = DataSyncFooterModel.footerText(migration: MigrationProgress(), status: status, transfer: .idle)
            for dot in Self.forbiddenDots {
                #expect(!text.contains(dot), "Forbidden joiner in \(text)")
            }
        }
    }

    @Test
    func newStringsAreLocalizedInAllLanguages() throws {
        let bundle = Bundle(for: MainController.self)
        let keys = [
            "Migrate Data",
            "Move conversations, models, and templates from an earlier version of FlowDown to this version.",
            "Delete Old Data",
            "Remove the data an earlier version of FlowDown kept on this device and in iCloud.",
            "Not all old data has been deleted. Tap to try again.",
            "Delete Old Data?",
            "This deletes the data an earlier version of FlowDown kept on this device and in iCloud. It can't be undone. Devices still using an earlier version of FlowDown will no longer see this data. Your data in this version is not affected.",
            "The old data on this device could not be deleted. Try again later.",
            "The old data in iCloud could not be deleted. Check your internet connection and iCloud settings, then try again.",
            "Check Not Finished",
            "The old data in iCloud could not be read, so nothing was deleted this time. Check your internet connection and iCloud settings, then try again.",
            "Some of the old data has not been moved yet, so nothing was deleted this time. Finish moving it, then delete the old data.",
            "The old data could not be checked, so nothing was deleted this time. Try again later.",
            "Some conversations are still downloading from iCloud. The update continues automatically once they are here.",
            "%@ To keep your iCloud data end-to-end encrypted, turn on Advanced Data Protection for iCloud in system Settings. Turning off sync keeps your data on this device and does not delete iCloud data.",
            "Delete",
            "Deleting…",
            "Deleting Old Data",
            "Old Data Deleted",
            "Old Data",
            "Clean Up and Reset",
            "Try Recovering Database",
            "Recover This Database?",
            "Recovering...",
            "Unable to Open This Database",
            "This database is damaged or isn't a FlowDown database. Nothing was changed.",
            "Add the conversations in a database that FlowDown set aside earlier. Your current data will not be changed.",
            "This database is damaged. Some messages may be missing or incomplete.",
            "1 conversation was not added because it is still in the old data. Try Migrate Data in Maintenance first.",
            "%lld conversations were not added because they are still in the old data. Try Migrate Data in Maintenance first.",
            "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. Databases that FlowDown set aside earlier are deleted too.",
            "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. The data an earlier version of FlowDown kept on this device is deleted too.",
            "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. The data an earlier version of FlowDown kept on this device and the databases FlowDown set aside are deleted too.",
            "The data an earlier version of FlowDown kept in iCloud is still there. To delete it, use Delete Old Data in Maintenance.",
            "Remove the data an earlier version of FlowDown kept on this device and in iCloud. Databases that FlowDown set aside are not deleted. You can still get their conversations back with Try Recovering Database.",
        ]
        for lang in ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"] {
            let path = try #require(bundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try #require(Bundle(path: path))
            for key in keys {
                let value = langBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
                #expect(value != "__MISSING__", "Missing '\(key)' in \(lang)")
                if lang != "en" {
                    #expect(value != key, "Untranslated '\(key)' in \(lang)")
                }
                for dot in Self.forbiddenDots {
                    #expect(!value.contains(dot), "Forbidden joiner in \(lang): \(value)")
                }
            }
        }
        let zhPath = try #require(bundle.path(forResource: "zh-Hans", ofType: "lproj"))
        let zhBundle = try #require(Bundle(path: zhPath))
        #expect(zhBundle.localizedString(forKey: "Migrate Data", value: nil, table: nil) == "\u{8FC1}\u{79FB}\u{6570}\u{636E}")
        #expect(zhBundle.localizedString(forKey: "%@.", value: nil, table: nil) == "%@\u{3002}")
        let synced = zhBundle.localizedString(forKey: "Up to date with iCloud.", value: nil, table: nil)
        #expect(synced == "\u{5DF2}\u{4E0E} iCloud \u{540C}\u{6B65}\u{3002}")
        #expect(zhBundle.localizedString(forKey: "Old Data", value: nil, table: nil) == "\u{65E7}\u{7248}\u{6570}\u{636E}")
        #expect(zhBundle.localizedString(forKey: "Clean Up and Reset", value: nil, table: nil) == "\u{6E05}\u{7406}\u{4E0E}\u{91CD}\u{7F6E}")
    }

    // MARK: - Eligibility

    @Test
    func deletionIsOfferedOnlyAfterAFullyCompletedMigration() {
        #expect(Self.fullyCompleted())

        var incomplete = Self.completedSnapshot
        incomplete.conversationsCompleted = false
        #expect(!Self.fullyCompleted(incomplete))

        var smallFilesPending = Self.completedSnapshot
        smallFilesPending.smallFilesCompleted = false
        #expect(!Self.fullyCompleted(smallFilesPending))

        var failed = Self.completedSnapshot
        failed.totalFailedCount = 1
        failed.conversationFailedCount = 1
        #expect(!Self.fullyCompleted(failed))

        var pullPending = Self.completedSnapshot
        pullPending.legacyCloudPullCompleted = false
        #expect(!Self.fullyCompleted(pullPending))

        var pullDeferred = Self.completedSnapshot
        pullDeferred.legacyCloudPullDeferred = true
        #expect(!Self.fullyCompleted(pullDeferred))

        var running = Self.completedSnapshot
        running.progress = MigrationProgress(phase: .conversations, completed: 1, total: 3)
        #expect(!Self.fullyCompleted(running))

        #expect(!Self.fullyCompleted(MigrationFlowSnapshot()))

        var stopped = Self.completedSnapshot
        stopped.progress = MigrationProgress(phase: .stopped)
        #expect(!Self.fullyCompleted(stopped))

        // "Migrate Data" is not over, whatever an earlier migration did.
        var unfinished = Self.completedSnapshot
        unfinished.isUnfinished = true
        #expect(!Self.fullyCompleted(unfinished))

        #expect(LegacyDataCleanup.hasLegacyData(hasLegacyDatabase: true, state: nil))
        #expect(!LegacyDataCleanup.hasLegacyData(hasLegacyDatabase: false, state: MigrationState()))
        #expect(LegacyDataCleanup.hasLegacyData(hasLegacyDatabase: false, state: MigrationState(completedConversations: ["a": 1])))
    }

    /// The history cannot be read then, and is not deleted. Everything on this device counts as before.
    @Test
    func signedOutOnlyWhatIsOnThisDeviceHasToBeMoved() {
        var persisted = Self.completedPersisted
        persisted.isSignedOut = true
        persisted.state?.legacyPullCompletedOnce = false
        persisted.state?.pendingLegacyCloudPull = true
        var snapshot = Self.completedSnapshot
        snapshot.legacyCloudPullCompleted = false
        #expect(Self.fullyCompleted(snapshot, persisted))
        (snapshot.legacyCloudPullDeferred, snapshot.isUnfinished) = (true, true)
        #expect(Self.fullyCompleted(snapshot, persisted), "only the history keeps it open")

        for change in [
            { $0.legacyCloudPullDeferred = false },
            { $0.smallFilesCompleted = false },
            { $0.conversationsCompleted = false },
            { $0.totalFailedCount = 1 },
            { $0.progress = MigrationProgress(phase: .conversations, completed: 1, total: 3) },
            { $0.progress = MigrationProgress(phase: .stopped) },
        ] as [(inout MigrationFlowSnapshot) -> Void] {
            var changed = snapshot
            change(&changed)
            #expect(!Self.fullyCompleted(changed, persisted))
        }
        for change in [
            { $0?.smallFilesCompleted = false },
            { $0?.conversationsCompleted = false },
            { $0?.itemsNotDownloaded = ["conversation:a"] },
            { $0?.targetAreaIdentity = "another-area" },
            { $0 = nil },
        ] as [(inout MigrationState?) -> Void] {
            var changed = persisted
            change(&changed.state)
            #expect(!Self.fullyCompleted(snapshot, changed))
        }
        persisted.isSignedOut = false
        #expect(!Self.fullyCompleted(snapshot, persisted))
    }

    /// #523: conversations can be migrated while the previous iCloud history is still unread (deferred pull, or
    /// 6.0.0 691/692). Until that catch-up has pulled and merged it, old data must not be deletable.
    @Test
    func catchUpPendingKeepsDeletionUnavailable() {
        var persisted = Self.completedPersisted

        // A rerun the person started was deferred after an earlier pull completed: only the person runs it again, and
        // old data stays until then.
        persisted.state?.pendingLegacyCloudPull = true
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
            state: persisted.state!, areaIdentity: Self.areaIdentity, syncEnabled: true,
        ))

        // First pull deferred: catch-up pending on next launch.
        persisted.state?.legacyPullCompletedOnce = false
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        #expect(DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
            state: persisted.state!, areaIdentity: Self.areaIdentity, syncEnabled: true,
        ))

        // Pull never completed (691/692) with sync on: catch-up pending. With sync off it never ran either.
        persisted = Self.completedPersisted
        persisted.state?.legacyPullCompletedOnce = false
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        persisted.syncEnabled = false
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))

        // The pull just finished in this run but its conversations are not merged yet: the snapshot already says
        // "pull completed", the persisted state does not.
        persisted = Self.completedPersisted
        persisted.state?.legacyPullCompletedOnce = false
        persisted.state?.pendingLegacyCloudPull = true
        var pulledThisRun = Self.completedSnapshot
        pulledThisRun.progress = MigrationProgress(phase: .stopped)
        #expect(!Self.fullyCompleted(pulledThisRun, persisted))
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))

        // Persisted state for another data area, failed items, unfinished phases, or no state at all.
        persisted = Self.completedPersisted
        persisted.areaIdentity = "other-area"
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        persisted = Self.completedPersisted
        persisted.state?.failedItems = ["conversation:a": MigrationFailureRecord(kind: .conversation, id: "a", title: "A", attempts: 1, lastError: "x", lastAttemptMs: 1)]
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        persisted = Self.completedPersisted
        persisted.state?.conversationsCompleted = false
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        persisted = Self.completedPersisted
        persisted.state = nil
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))

        // Undelivered or undecodable legacy CloudKit records keep deletion unavailable until a clean rerun clears them.
        persisted = Self.completedPersisted
        persisted.state?.legacyPullSkippedRecords = 1
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))
        persisted.state?.legacyPullSkippedRecords = nil
        #expect(Self.fullyCompleted(Self.completedSnapshot, persisted))

        // Blocked items left over from a pull also keep deletion unavailable.
        persisted = Self.completedPersisted
        persisted.state?.legacyPullBlockedItems = ["conversation:a"]
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))

        // So does what is still to be downloaded from iCloud before it can be moved.
        persisted = Self.completedPersisted
        persisted.state?.itemsNotDownloaded = ["conversation:a"]
        #expect(!Self.fullyCompleted(Self.completedSnapshot, persisted))

        // Once the catch-up pulled and merged the history, deletion is offered.
        #expect(Self.fullyCompleted())
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
            state: Self.completedState, areaIdentity: Self.areaIdentity, syncEnabled: true,
        ))
    }

    // MARK: - Deletion With Fakes

    private final class CloudFake: @unchecked Sendable {
        var calls = 0
        var failuresRemaining = 0
    }

    private final class FailingFileManager: FileManager {
        override func removeItem(at _: URL) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private struct Fixture {
        let documents: URL
        let defaults: UserDefaults
        let suite: String
        let cloud = CloudFake()

        func dependencies(fileManager: FileManager = .default, onClose: @escaping () -> Void = {}) -> LegacyDataCleanup.Dependencies {
            let cloud = cloud
            return LegacyDataCleanup.Dependencies(
                documentsDirectory: { documents },
                fileManager: fileManager,
                closeLegacyReader: onClose,
                deleteCloudZone: {
                    cloud.calls += 1
                    if cloud.failuresRemaining > 0 {
                        cloud.failuresRemaining -= 1
                        throw NSError(domain: "CKErrorDomain", code: 4)
                    }
                },
                defaults: defaults,
            )
        }

        var objectsDB: URL { documents.appendingPathComponent("Objects.db", isDirectory: true) }
        var objectsDebugDB: URL { documents.appendingPathComponent("Objects+Debug.db", isDirectory: true) }

        static func make() throws -> Fixture {
            let documents = try StorageUnitTestSupport.makeTempDir("LegacyDataCleanup")
            try StorageUnitTestSupport.writeFiles([
                "Objects.db/database.db": Data("legacy".utf8),
                "Objects.db/database.db-wal": Data("wal".utf8),
                "Objects+Debug.db/database.db": Data("legacy-debug".utf8),
                "Objects+Recovery+1.db/database.db": Data("recovery".utf8),
                "Models.Local/model/weights.bin": Data("weights".utf8),
                "notes.txt": Data("keep".utf8),
            ], in: documents)
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("LegacyDataCleanup")
            return Fixture(documents: documents, defaults: defaults, suite: suite)
        }

        func tearDown() {
            try? FileManager.default.removeItem(at: documents)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @Test
    func confirmDeletesTheLocalDatabaseAndTheCloudZoneOnly() async throws {
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        var closed = 0
        try await LegacyDataCleanup.deleteLegacyData(using: fixture.dependencies(onClose: { closed += 1 }))

        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: fixture.objectsDB.path))
        #expect(!fm.fileExists(atPath: fixture.objectsDebugDB.path))
        #expect(fixture.cloud.calls == 1)
        #expect(closed == 1)
        #expect(LegacyDataCleanup.isDeleted(defaults: fixture.defaults))
        // Nothing else in Documents is touched.
        #expect(fm.fileExists(atPath: fixture.documents.appendingPathComponent("Objects+Recovery+1.db/database.db").path))
        #expect(fm.fileExists(atPath: fixture.documents.appendingPathComponent("Models.Local/model/weights.bin").path))
        #expect(fm.fileExists(atPath: fixture.documents.appendingPathComponent("notes.txt").path))
    }

    @Test
    func cloudFailureKeepsTheFlagOffAndRetryFinishes() async throws {
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        fixture.cloud.failuresRemaining = 1

        await #expect(throws: LegacyDataCleanupError.cloudDeleteFailed) {
            try await LegacyDataCleanup.deleteLegacyData(using: fixture.dependencies())
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.objectsDB.path), "local part already deleted")
        #expect(!LegacyDataCleanup.isDeleted(defaults: fixture.defaults))

        try await LegacyDataCleanup.deleteLegacyData(using: fixture.dependencies())
        #expect(fixture.cloud.calls == 2)
        #expect(LegacyDataCleanup.isDeleted(defaults: fixture.defaults))
    }

    @Test
    func localFailureStopsBeforeTouchingCloudAndCanBeRetried() async throws {
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }

        await #expect(throws: LegacyDataCleanupError.localDeleteFailed) {
            try await LegacyDataCleanup.deleteLegacyData(using: fixture.dependencies(fileManager: FailingFileManager()))
        }
        #expect(fixture.cloud.calls == 0)
        #expect(FileManager.default.fileExists(atPath: fixture.objectsDB.path))
        #expect(!LegacyDataCleanup.isDeleted(defaults: fixture.defaults))

        try await LegacyDataCleanup.deleteLegacyData(using: fixture.dependencies())
        #expect(!FileManager.default.fileExists(atPath: fixture.objectsDB.path))
        #expect(fixture.cloud.calls == 1)
        #expect(LegacyDataCleanup.isDeleted(defaults: fixture.defaults))
    }

    @Test
    func alreadyDeletedZoneCountsAsDeleted() {
        #expect(LegacyCloudKitZoneDeleter.isAlreadyDeleted(CKErrorFake.make(.zoneNotFound)))
        #expect(LegacyCloudKitZoneDeleter.isAlreadyDeleted(CKErrorFake.make(.userDeletedZone)))
        #expect(!LegacyCloudKitZoneDeleter.isAlreadyDeleted(CKErrorFake.make(.networkUnavailable)))
        #expect(!LegacyCloudKitZoneDeleter.isAlreadyDeleted(CKErrorFake.make(.notAuthenticated)))
        #expect(!LegacyCloudKitZoneDeleter.isAlreadyDeleted(CocoaError(.fileNoSuchFile)))
    }

    // MARK: - Settings Rows

    private func makeController(
        fixture: Fixture,
        hasLegacyDatabase: Bool = true,
        persisted: LegacyDataCleanup.PersistedMigration = DataControlLegacyDataTests.completedPersisted,
    ) -> SettingController.SettingContent.MaintenanceController {
        let controller = SettingController.SettingContent.MaintenanceController()
        controller.legacyCleanupDependencies = fixture.dependencies()
        controller.hasLegacyDatabaseProvider = { hasLegacyDatabase }
        controller.persistedMigrationProvider = { persisted }
        controller.setAsideDatabasesProvider = { [] }
        controller.isMovingOldDataProvider = { false }
        controller.loadViewIfNeeded()
        return controller
    }

    private func prepareMonitor() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let monitor = DataAreaSyncStatusMonitor.shared
        monitor.syncEnabledProvider = { false }
        monitor.activeAreaProvider = { nil }
        monitor.downloadingCountProvider = { 0 }
        monitor.unreadableSummaryProvider = { .empty }
    }

    private static func allLabelTexts(in view: UIView) -> [String] {
        var result: [String] = []
        if let label = view as? UILabel, let text = label.text { result.append(text) }
        for sub in view.subviews {
            result.append(contentsOf: allLabelTexts(in: sub))
        }
        return result
    }

    @Test
    func oldDataRowsLiveInMaintenanceNotOnTheDataPage() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }

        let dataPage = SettingController.SettingContent.DataControlController()
        dataPage.loadViewIfNeeded()
        let dataLabels = Self.allLabelTexts(in: dataPage.view)
        #expect(!dataLabels.contains(String(localized: "Migrate Data")))
        #expect(!dataLabels.contains(String(localized: "Delete Old Data")))
        #expect(dataLabels.contains(String(localized: "Enable iCloud Sync")))
        #expect(dataLabels.contains(String(localized: "Maintenance")))

        let maintenance = makeController(fixture: fixture)
        maintenance.applyLegacyDataRows(Self.completedSnapshot)
        let rows = maintenance.stackView.arrangedSubviews
        let migrateIndex = try #require(rows.firstIndex { $0 === maintenance.reimportICloudContainer })
        let deleteIndex = try #require(rows.firstIndex { $0 === maintenance.deleteLegacyDataContainer })
        #expect(maintenance.reimportICloudRow?.titleLabel.text == String(localized: "Migrate Data"))
        #expect(maintenance.deleteLegacyDataRow?.titleLabel.text == String(localized: "Delete Old Data"))
        // The two old-data rows form their own "Old Data" section at the top; Clean Up, Erase All Data and Reset
        // follow under "Clean Up and Reset".
        #expect(migrateIndex < deleteIndex)
        let setAsideIndex = try #require(rows.firstIndex { $0 === maintenance.setAsideDatabasesContainer })
        #expect(migrateIndex < setAsideIndex && setAsideIndex < deleteIndex)
        #expect(maintenance.setAsideDatabasesContainer?.isHidden == true)
        let headerIndex = try #require(rows.firstIndex { $0 === maintenance.legacyDataHeaderContainer })
        #expect(headerIndex < migrateIndex)
        #expect(maintenance.legacyDataHeaderContainer?.isHidden == false)
        #expect(maintenance.legacyDataHeaderSeparator?.isHidden == false)
        let labels = Self.allLabelTexts(in: maintenance.view)
        let oldDataHeaderIndex = try #require(labels.firstIndex(of: String(localized: "Old Data")))
        let cleanUpHeaderIndex = try #require(labels.firstIndex(of: String(localized: "Clean Up and Reset")))
        let cleanUpIndex = try #require(labels.firstIndex(of: String(localized: "Clean Up")))
        let migrateLabelIndex = try #require(labels.firstIndex(of: String(localized: "Migrate Data")))
        let deleteLabelIndex = try #require(labels.firstIndex(of: String(localized: "Delete Old Data")))
        #expect(oldDataHeaderIndex < migrateLabelIndex)
        #expect(migrateLabelIndex < deleteLabelIndex)
        #expect(deleteLabelIndex < cleanUpHeaderIndex)
        #expect(cleanUpHeaderIndex < cleanUpIndex)
        #expect(labels.contains(String(localized: "Erase All Data")))
        #expect(labels.contains(String(localized: "Reset")))
        for text in labels {
            for dot in Self.forbiddenDots {
                #expect(!text.contains(dot), "forbidden dot in Maintenance label: \(text)")
            }
        }
    }

    @Test
    func oldDataSectionHidesWithItsHeaderWhenBothRowsAreHidden() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let controller = makeController(fixture: fixture)

        // Only "Migrate Data" visible: the section and its header stay.
        var incomplete = Self.completedSnapshot
        incomplete.conversationsCompleted = false
        controller.applyLegacyDataRows(incomplete)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)
        #expect(controller.legacyDataHeaderContainer?.isHidden == false)
        #expect(controller.legacyDataHeaderSeparator?.isHidden == false)

        // Old data deleted: both rows hidden, so the whole "Old Data" section goes, header included.
        fixture.defaults.set(true, forKey: LegacyDataCleanup.deletedDefaultsKey)
        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.reimportICloudContainer?.isHidden == true)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)
        #expect(controller.legacyDataHeaderContainer?.isHidden == true)
        #expect(controller.legacyDataHeaderSeparator?.isHidden == true)

        // A database that was set aside is not old data that was deleted: its row stays, with the header.
        controller.setAsideDatabasesProvider = { [SetAsideDatabase(directory: URL(fileURLWithPath: "/nowhere"), date: .now, size: 1)] }
        await controller.loadSetAsideDatabases()
        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.setAsideDatabasesContainer?.isHidden == false)
        #expect(controller.legacyDataHeaderContainer?.isHidden == false)
        controller.setAsideDatabasesProvider = { [] }
        await controller.loadSetAsideDatabases()
        controller.applyLegacyDataRows(Self.completedSnapshot)

        // "Clean Up and Reset" is always shown with its rows.
        let rows = controller.stackView.arrangedSubviews
        let visibleLabels = rows.filter { !$0.isHidden }.flatMap { Self.allLabelTexts(in: $0) }
        #expect(!visibleLabels.contains(String(localized: "Old Data")))
        #expect(!visibleLabels.contains(String(localized: "Migrate Data")))
        #expect(!visibleLabels.contains(String(localized: "Delete Old Data")))
        for text in ["Clean Up and Reset", "Clean Up", "Erase All Data", "Reset"] {
            #expect(visibleLabels.contains(String(localized: String.LocalizationValue(text))), "missing \(text)")
        }

        // A reopened page in this state never shows the section.
        let reopened = makeController(fixture: fixture)
        #expect(reopened.legacyDataHeaderContainer?.isHidden == true)
        #expect(reopened.reimportICloudContainer?.isHidden == true)
    }

    @Test
    func deleteRowIsHiddenUntilMigrationFullyCompletes() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let controller = makeController(fixture: fixture)

        var incomplete = Self.completedSnapshot
        incomplete.conversationsCompleted = false
        controller.applyLegacyDataRows(incomplete)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)

        var failed = Self.completedSnapshot
        failed.totalFailedCount = 2
        controller.applyLegacyDataRows(failed)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)

        var deferred = Self.completedSnapshot
        deferred.legacyCloudPullDeferred = true
        controller.applyLegacyDataRows(deferred)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)

        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataSeparator?.isHidden == false)

        // A device that never had FlowDown 5.x data is not offered the deletion.
        var freshPersisted = Self.completedPersisted
        freshPersisted.state?.completedConversations = [:]
        freshPersisted.state?.completedSmallFiles = [:]
        let fresh = makeController(fixture: fixture, hasLegacyDatabase: false, persisted: freshPersisted)
        fresh.applyLegacyDataRows(Self.completedSnapshot)
        #expect(fresh.deleteLegacyDataContainer?.isHidden == true)
    }

    @Test
    func catchUpPendingHidesTheDeleteRowAndBlocksDeletion() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let coordinator = DataAreaMigrationCoordinator.shared
        let previousSnapshot = coordinator.uiSnapshot.value
        defer { coordinator.uiSnapshot.send(previousSnapshot) }
        coordinator.uiSnapshot.send(Self.completedSnapshot)

        // Conversations migrated, previous iCloud history still waiting for the catch-up pull.
        var pending = Self.completedPersisted
        pending.state?.pendingLegacyCloudPull = true
        pending.state?.legacyPullCompletedOnce = false
        let controller = makeController(fixture: fixture, persisted: pending)
        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)
        #expect(controller.deleteLegacyDataSeparator?.isHidden == true)

        // Even if deletion were triggered, the re-check under the data-area gate refuses it.
        await #expect(throws: LegacyDataCleanupError.migrationNotFinished) {
            try await controller.performLegacyDataDeletion()
        }
        #expect(FileManager.default.fileExists(atPath: fixture.objectsDB.path))
        #expect(fixture.cloud.calls == 0)
        #expect(!LegacyDataCleanup.isDeleted(defaults: fixture.defaults))

        // After the catch-up merged the history, the row appears.
        controller.persistedMigrationProvider = { Self.completedPersisted }
        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.deleteLegacyDataContainer?.isHidden == false)
    }

    /// The migration page over Settings was closed while it deleted.
    @Test(arguments: [true, false])
    func theRowsFollowADeletionOfTheMigrationPage(succeeds: Bool) async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let coordinator = DataAreaMigrationCoordinator.shared
        let previousSnapshot = coordinator.uiSnapshot.value
        defer {
            coordinator.uiSnapshot.send(previousSnapshot)
            OldDataDeletionRun.shared.phase.send(.none)
        }
        coordinator.uiSnapshot.send(Self.completedSnapshot)
        let controller = makeController(fixture: fixture)
        #expect(controller.deleteLegacyDataContainer?.isHidden == false)

        fixture.cloud.failuresRemaining = succeeds ? 0 : 1
        let dependencies = fixture.dependencies()
        let deletion = try #require(OldDataDeletionRun.shared.start { try await LegacyDataCleanup.deleteLegacyData(using: dependencies) })
        // Shown on the page that "Migrate Data" opens.
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        await deletion.value
        #expect(controller.deleteLegacyDataContainer?.isHidden == succeeds)
        // Until "Done" is tapped there, that page says that it is deleted.
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.legacyDataHeaderContainer?.isHidden == false)
        MigrationFlow(entry: .reimport).finish()
        #expect(controller.reimportICloudContainer?.isHidden == succeeds)
        #expect(controller.legacyDataHeaderContainer?.isHidden == succeeds)
        if !succeeds {
            #expect(controller.deleteLegacyDataRow?.descriptionLabel.text == String(localized: "Not all old data has been deleted. Tap to try again."))
        }
    }

    @Test
    func confirmedDeletionHidesBothRowsAndFailureKeepsRetry() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let coordinator = DataAreaMigrationCoordinator.shared
        let previousSnapshot = coordinator.uiSnapshot.value
        defer { coordinator.uiSnapshot.send(previousSnapshot) }
        coordinator.uiSnapshot.send(Self.completedSnapshot)

        let controller = makeController(fixture: fixture)
        controller.applyLegacyDataRows(Self.completedSnapshot)
        #expect(controller.deleteLegacyDataContainer?.isHidden == false)

        // iCloud fails: the local database is gone, the row stays and asks to try again.
        fixture.cloud.failuresRemaining = 1
        await #expect(throws: LegacyDataCleanupError.cloudDeleteFailed) {
            try await controller.performLegacyDataDeletion()
        }
        #expect(controller.legacyDeletionFailed)
        #expect(controller.deleteLegacyDataContainer?.isHidden == false)
        #expect(controller.reimportICloudContainer?.isHidden == false)
        #expect(controller.deleteLegacyDataRow?.descriptionLabel.text == String(localized: "Not all old data has been deleted. Tap to try again."))
        #expect(!FileManager.default.fileExists(atPath: fixture.objectsDB.path))

        // Retry succeeds: both rows disappear for good.
        coordinator.uiSnapshot.send(Self.completedSnapshot)
        try await controller.performLegacyDataDeletion()
        #expect(fixture.cloud.calls == 2)
        #expect(!controller.legacyDeletionFailed)
        #expect(controller.deleteLegacyDataContainer?.isHidden == true)
        #expect(controller.reimportICloudContainer?.isHidden == true)
        #expect(controller.reimportICloudSeparator?.isHidden == true)
        #expect(controller.legacyDataHeaderContainer?.isHidden == true)
        #expect(controller.legacyDataHeaderSeparator?.isHidden == true)

        let reopened = makeController(fixture: fixture)
        reopened.applyLegacyDataRows(Self.completedSnapshot)
        #expect(reopened.deleteLegacyDataContainer?.isHidden == true)
        #expect(reopened.reimportICloudContainer?.isHidden == true)
    }

    @Test
    func deletionRefusesWhenMigrationIsNotFinished() async throws {
        try await prepareMonitor()
        defer { DataAreaSyncStatusMonitor.shared.resetForTesting() }
        let fixture = try Fixture.make()
        defer { fixture.tearDown() }
        let coordinator = DataAreaMigrationCoordinator.shared
        let previousSnapshot = coordinator.uiSnapshot.value
        defer { coordinator.uiSnapshot.send(previousSnapshot) }
        var failed = Self.completedSnapshot
        failed.totalFailedCount = 1
        coordinator.uiSnapshot.send(failed)

        let controller = makeController(fixture: fixture)
        await #expect(throws: LegacyDataCleanupError.migrationNotFinished) {
            try await controller.performLegacyDataDeletion()
        }
        #expect(FileManager.default.fileExists(atPath: fixture.objectsDB.path))
        #expect(fixture.cloud.calls == 0)
        #expect(!LegacyDataCleanup.isDeleted(defaults: fixture.defaults))
    }
}

private enum CKErrorFake {
    static func make(_ code: CKError.Code) -> Error {
        CKError(code)
    }
}
