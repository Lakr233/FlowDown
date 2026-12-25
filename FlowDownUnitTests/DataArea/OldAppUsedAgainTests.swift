import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// FlowDown 5.x used again after its data was moved to 6.0. The ones named `control, …` run the same steps without the
/// trigger. The old iCloud history, the old iCloud zone, `Documents` and the settings are stand-ins.
@Suite(.serialized, .globalAppState)
struct OldAppUsedAgainTests {
    typealias Sandbox = DataAreaSandbox

    // MARK: Written in 5.x After the Move

    private static let oldTitle = "Old chat", newTitle = "Begun in 5.x later"
    private static let oldText = "said before the update", addedText = "added in 5.x later", newText = "said only in 5.x later"
    private static let everything = [oldText, addedText, newText].sorted()

    @Test @MainActor
    func `conversations and messages written in 5.x after the update appear in 6.0`() async throws {
        try await Self.withUpgrade("old-again") { app in
            try await app.launch()
            await app.quit()
            try app.write5xLater()
            try await app.launch()
            #expect(app.listedTitles() == [Self.newTitle, Self.oldTitle])
            let (moved, old) = try (app.textsInNewData(), app.textsInOldData())
            #expect(moved == Self.everything, "in the 5.x database: \(old)")
        }
    }

    @Test @MainActor
    func `Delete Old Data does not delete messages that exist only in the old data`() async throws {
        try await Self.withUpgrade("old-delete") { app in
            try await app.launch()
            await app.quit()
            try app.write5xLater()
            try await app.launch()
            let result = await app.deleteOldData()
            print("Delete Old Data: \(result)")
            let left = try Set(app.textsInNewData() + app.textsInOldData()).sorted()
            #expect(left == Self.everything, "Delete Old Data: \(result)")
        }
    }

    @Test @MainActor
    func `Delete Old Data keeps everything while the old iCloud history cannot be read, and can be tried again`() async throws {
        try await Self.withUpgrade("old-offline") { app in
            try await app.launch()
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { Offline() }
            let offline = await app.deleteOldData()
            #expect(offline == Deletion(isOffered: true, error: .oldICloudNotRead, isDatabaseGone: false, zoneDeletions: 0))

            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { NothingNewInOldCloud() }
            let online = await app.deleteOldData()
            #expect(online == Deletion(isOffered: true, error: nil, isDatabaseGone: true, zoneDeletions: 1))
            #expect(try app.textsInNewData() == [Self.oldText])
        }
    }

    @Test @MainActor
    func `what another device still wrote in 5.x is moved before Delete Old Data deletes it`() async throws {
        try await Self.withUpgrade("old-elsewhere") { app in
            try await app.launch()
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { WrittenElsewhere() }
            let result = await app.deleteOldData()
            #expect(result == Deletion(isOffered: true, error: nil, isDatabaseGone: true, zoneDeletions: 1))
            #expect(try app.textsInNewData() == [Self.oldText, Self.newText].sorted())
        }
    }

    @Test @MainActor
    func `after Erase All Data, Delete Old Data brings nothing back`() async throws {
        try await Self.withUpgrade("old-erased") { app in
            try await app.launch()
            try await DataMaintenance.eraseAllData()
            await app.settle()
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { WrittenElsewhere() }
            let result = await app.deleteOldData()
            #expect(result.error == nil && result.isDatabaseGone, "Delete Old Data: \(result)")
            #expect(try app.textsInNewData().isEmpty)
            #expect(app.listedTitles().isEmpty)
        }
    }

    @Test @MainActor
    func `control, what was written in 5.x before the update is in 6.0 and survives Delete Old Data`() async throws {
        try await Self.withUpgrade("old-before") { app in
            try app.write5xLater()
            try await app.launch()
            await app.quit()
            try await app.launch()
            #expect(app.listedTitles() == [Self.newTitle, Self.oldTitle])
            #expect(try app.textsInNewData() == Self.everything)
            let result = await app.deleteOldData()
            #expect(result == Deletion(isOffered: true, error: nil, isDatabaseGone: true, zoneDeletions: 1))
            #expect(try app.textsInNewData() == Self.everything)
        }
    }

    @Test @MainActor
    func `control, Migrate Data brings what was written in 5.x after the update`() async throws {
        try await Self.withUpgrade("old-by-hand") { app in
            try await app.launch()
            await app.quit()
            try app.write5xLater()
            try await app.launch()
            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await app.settle()
            #expect(app.listedTitles() == [Self.newTitle, Self.oldTitle])
            #expect(try app.textsInNewData() == Self.everything)
        }
    }

    // MARK: Other Devices That Still Use 5.x

    private static let updateOtherDevices = "Update FlowDown on your other devices too. New content on devices running earlier versions appears here only after they're updated."

    @Test @MainActor
    func `Settings asks to update the other devices as long as the old data can be deleted`() async throws {
        try await Self.withUpgrade("old-notice") { app in
            let deleted = UserDefaults.standard.object(forKey: LegacyDataCleanup.deletedDefaultsKey)
            defer { UserDefaults.standard.set(deleted, forKey: LegacyDataCleanup.deletedDefaultsKey) }
            UserDefaults.standard.removeObject(forKey: LegacyDataCleanup.deletedDefaultsKey)
            let notice = String(localized: String.LocalizationValue(Self.updateOtherDevices))
            try await app.launch()
            let page = SettingController.SettingContent.DataControlController()
            page.loadViewIfNeeded()
            let texts = Self.shownTexts(in: page.view)
            let index = try #require(texts.firstIndex(of: notice), "shown in Settings: \(texts)")
            #expect(try index > #require(texts.firstIndex(of: String(localized: "Enable iCloud Sync"))))
            #expect(try index < #require(texts.firstIndex(of: String(localized: "Maintenance"))))

            // Deleted on the next page, then back.
            UserDefaults.standard.set(true, forKey: LegacyDataCleanup.deletedDefaultsKey)
            page.beginAppearanceTransition(true, animated: false)
            page.endAppearanceTransition()
            #expect(!Self.shownTexts(in: page.view).contains(notice))
        }
    }

    @Test @MainActor
    func `control, while the old data is not moved completely Settings does not ask to update the other devices`() async throws {
        try await Self.withUpgrade("old-notice-early") { app in
            try await app.launch()
            var moving = DataAreaMigrationCoordinator.shared.uiSnapshot.value
            moving.conversationsCompleted = false
            DataAreaMigrationCoordinator.shared.uiSnapshot.send(moving)
            let page = SettingController.SettingContent.DataControlController()
            page.loadViewIfNeeded()
            await app.settle()
            let texts = Self.shownTexts(in: page.view)
            #expect(texts.contains(String(localized: "Enable iCloud Sync")))
            #expect(!texts.contains(String(localized: String.LocalizationValue(Self.updateOtherDevices))))
        }
    }

    @Test @MainActor
    func `the page before the update asks to update the other devices`() throws {
        let page = MigrationIntroPage(flow: MigrationFlow(entry: .intro))
        page.loadViewIfNeeded()
        let footer = try #require(page.tableView(page.tableView, viewForFooterInSection: 0) as? UITableViewHeaderFooterView)
        let text = (footer.contentConfiguration as? UIListContentConfiguration)?.text
        #expect(text == String(localized: String.LocalizationValue(Self.updateOtherDevices)))
    }

    @MainActor
    private static func shownTexts(in view: UIView) -> [String] {
        if view.isHidden { return [] }
        if let label = view as? UILabel { return [label.text ?? ""] }
        return view.subviews.flatMap(shownTexts(in:))
    }

    // MARK: The App

    private struct Deletion: Equatable {
        /// Whether Settings showed "Delete Old Data".
        var isOffered: Bool
        var error: LegacyDataCleanupError?
        var isDatabaseGone: Bool
        var zoneDeletions: Int
    }

    /// The old iCloud history was read to its end and held nothing more than this device has.
    private struct NothingNewInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .completed(LegacyPullDelta()) }
    }

    private struct Offline: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .deferred("offline") }
    }

    /// One conversation of a device that still uses 5.x.
    private struct WrittenElsewhere: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let (id, date) = (UUID().uuidString, Date().addingTimeInterval(-600))
            var delta = LegacyPullDelta()
            delta.conversations = [LegacyConversationRow(objectId: id, title: newTitle, creation: date, shouldAutoRename: false, modified: date)]
            delta.messages = [LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                objectId: UUID().uuidString, creation: date, modified: date, role: Message.Role.user.rawValue, document: newText,
            ))]
            return .completed(delta)
        }
    }

    @MainActor
    private static func withUpgrade(_ label: String, _ body: @MainActor (UpgradedApp) async throws -> Void) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync(label) { sandbox in
            let app = try UpgradedApp(sandbox: sandbox)
            do { try await body(app) } catch {
                await app.restore()
                throw error
            }
            await app.restore()
        }
    }

    /// 6.0 launched and quit on a sandbox that has a 5.x database, by the calls `AppDelegate` makes; `restore()` gives the test
    /// host its own state back (as `AppTestHarness` of `DataAreaSettingsReviewFixesTests`).
    @MainActor
    private final class UpgradedApp {
        let sandbox: Sandbox
        private let documents: URL
        private let oldDatabase: URL
        private let oldId = UUID().uuidString, newId = UUID().uuidString
        private let reader: LegacySQLiteReader
        private let secretStore = SecretStore(backend: FakeKeychainBackend())
        private let defaults: UserDefaults
        private let defaultsSuite: String
        private let zoneDeletions = OSAllocatedUnfairLock(initialState: 0)

        private let previousEnvironment: AppEnvironment.Container?
        private let rootSource = FDConvSession.packageRootSource
        private let prepare = ConversationManager.prepareDataAreaAtLaunch
        private let syncEnabled = SyncSettings.isSyncEnabled
        private let guide = ConversationManager.shouldShowGuideMessage
        private let modelSecrets = ModelManager.shared.secretStore
        private let serverSecrets = MCPService.shared.secretStore
        private let connectionFactory = MCPService.shared.connectionFactory
        private let autoCreates = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        init(sandbox: Sandbox) throws {
            self.sandbox = sandbox
            documents = sandbox.folder.appendingPathComponent("Documents", isDirectory: true)
            oldDatabase = documents.appendingPathComponent("Objects.db", isDirectory: true)
            (defaults, defaultsSuite) = try StorageUnitTestSupport.makeDefaults("LegacyData")
            let (oldId, day) = (oldId, Date().addingTimeInterval(-10 * 86400))
            try Self.write5x(in: oldDatabase) { database in
                try Self.addChat(OldAppUsedAgainTests.oldTitle, id: oldId, at: day, to: database)
                try Self.addMessage(OldAppUsedAgainTests.oldText, in: oldId, at: day.addingTimeInterval(1), to: database)
            }
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            reader = LegacySQLiteReader(databaseDir: oldDatabase)
            previousEnvironment = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
        }

        /// In 5.x, an hour ago: one more message in the old chat, and a new chat.
        func write5xLater() throws {
            let (oldId, newId, hour) = (oldId, newId, Date().addingTimeInterval(-3600))
            try Self.write5x(in: oldDatabase) { database in
                try Self.addMessage(OldAppUsedAgainTests.addedText, in: oldId, at: hour, to: database)
                try Self.addChat(OldAppUsedAgainTests.newTitle, id: newId, at: hour.addingTimeInterval(60), to: database)
                try Self.addMessage(OldAppUsedAgainTests.newText, in: newId, at: hour.addingTimeInterval(61), to: database)
            }
        }

        private static func write5x(in folder: URL, _ write: (SQLiteTestSeeder) throws -> Void) throws {
            let database = try SQLiteTestSeeder(databaseDir: folder)
            defer { database.close() }
            try write(database)
            try database.checkpointAndClose()
        }

        private static func addChat(_ title: String, id: String, at date: Date, to database: SQLiteTestSeeder) throws {
            _ = try database.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title)
                $0.update(\.creation, to: date)
                $0.update(\.modified, to: date)
            }
        }

        private static func addMessage(_ text: String, in chat: String, at date: Date, to database: SQLiteTestSeeder) throws {
            _ = try database.makeMessage(with: chat) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: text)
                $0.update(\.creation, to: date)
                $0.update(\.modified, to: date)
            }
        }

        /// 6.0 starts, signed in to iCloud and with sync on, and moves what is due; the old iCloud history can be read.
        func launch() async throws {
            install()
            let coordinator = DataAreaMigrationCoordinator.shared
            coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: false)
            DataAreaSyncStatusMonitor.shared.start()
            await coordinator.waitForBackgroundMigration()
            await ConversationManager.shared.conversationFilesListed()
            if let area = FDConvDataArea.activeArea { sandbox.track(area) }
            await settle()
            let isPublished = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { coordinator.uiSnapshot.value.progress.phase == .completed }
            let state = try #require(coordinator.currentState)
            try #require(isPublished && state.smallFilesCompleted && state.conversationsCompleted && state.legacyPullCompletedOnce && state.failedItems.isEmpty)
        }

        private func install() {
            let sandbox = sandbox
            let directories = sandbox.directories
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { sync in sandbox.environment(iCloud: true, syncEnabled: sync) }
            FDConvSession.packageRootSource = .init(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })
            ConversationManager.prepareDataAreaAtLaunch = { _ = try FDConvDataArea.prepare() }
            ConversationManager.shouldShowGuideMessage = false
            SyncSettings.setSyncEnabled(true)
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { NothingNewInOldCloud() }
            let appGroupModels = sandbox.folder.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
            let localModels = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
            DataMaintenance.secretStore = secretStore
            DataMaintenance.appGroupCloudModelsURL = { appGroupModels }
            DataMaintenance.localModelDirProvider = { localModels }
            DataMaintenance.evaluationDeleteHandler = { _ in }
        }

        func quit() async {
            await settle()
            ChatSelection.shared.select(.none)
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            await ConversationManager.shared.files.resetAndStopReconciler()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaQueue.drainAllQueues()
            DataAreaSyncStatusMonitor.shared.resetForTesting()
            legacyDB.close()
        }

        func restore() async {
            await quit()
            FDConvDataArea.resetForTesting()
            DataAreaStorageQuotaTracker.shared.reset()
            DataMaintenance.resetHooksForTesting()
            AppEnvironment.restoreForTesting(previousEnvironment)
            SyncSettings.setSyncEnabled(syncEnabled)
            ConversationManager.shouldShowGuideMessage = guide
            FDConvSession.packageRootSource = rootSource
            ConversationManager.prepareDataAreaAtLaunch = prepare
            ModelManager.shared.secretStore = modelSecrets
            MCPService.shared.secretStore = serverSecrets
            MCPService.shared.connectionFactory = connectionFactory
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = autoCreates
            defaults.removePersistentDomain(forName: defaultsSuite)
            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }

        /// Every write is on disk, the index has it, and the list shows it.
        func settle() async {
            await DataAreaQueue.drainAllQueues()
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            // An unfinished migration shows what it moved up to a second later.
            await MainActor.run { ConversationManager.shared.showWaitingChanges() }
        }

        // MARK: What the Person Has

        func listedTitles() -> [String] { ConversationManager.shared.conversations.value.values.map(\.title).sorted() }

        private static func known(in text: String) -> [String] { OldAppUsedAgainTests.everything.filter(text.contains) }

        func textsInNewData() throws -> [String] {
            let root = try #require(FDConvDataArea.activeArea).conversationsURL
            return try FDConvStore.packages(root: root).flatMap { package in
                try Self.known(in: String(contentsOf: ConversationPackage.jsonlURL(package: package), encoding: .utf8))
            }.sorted()
        }

        func textsInOldData() throws -> [String] {
            guard FileManager.default.fileExists(atPath: oldDatabase.path) else { return [] }
            let reader = LegacySQLiteReader(databaseDir: oldDatabase)
            defer { reader.close() }
            return reader.conversationList().flatMap { reader.listMessages(within: $0.id) }.flatMap { Self.known(in: $0.document) }.sorted()
        }

        /// Settings > Data > Maintenance > "Delete Old Data", confirmed. Only this sandbox's folder is deleted.
        func deleteOldData() async -> Deletion {
            let (documents, reader, zoneDeletions) = (documents, reader, zoneDeletions)
            let page = SettingController.SettingContent.MaintenanceController()
            page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
                documentsDirectory: { documents },
                fileManager: .default,
                closeLegacyReader: { reader.close() },
                deleteCloudZone: { zoneDeletions.withLock { $0 += 1 } },
                defaults: defaults,
            )
            page.loadViewIfNeeded()
            var result = Deletion(isOffered: page.deleteLegacyDataContainer?.isHidden == false, error: nil, isDatabaseGone: false, zoneDeletions: 0)
            let (_, asked) = await LegacyDataCleanup.confirmation(), run = OldDataDeletionRun.shared
            await run.start(onOwnPage: true, asked: asked) { try await page.performLegacyDataDeletion() }?.value
            if case let .failed(error) = run.phase.value { result.error = error as? LegacyDataCleanupError ?? .notChecked }
            run.forgetResult()
            result.isDatabaseGone = !FileManager.default.fileExists(atPath: oldDatabase.path)
            result.zoneDeletions = zoneDeletions.withLock { $0 }
            return result
        }
    }
}
