import AlertController
import CloudKit
import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// "Erase All Data" also deletes the 5.x database on this device, after everything else, and "Delete Old Data" gets to its end
/// when nobody is signed in to iCloud.
@Suite(.serialized, .globalAppState)
struct EraseOldDatabaseTests {
    typealias F = DataAreaFixtures
    typealias E = EraseInBackgroundTests
    private typealias Page = SettingController.SettingContent.MaintenanceController

    private static let plain = "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices."
    private static let withSetAside = plain + " Databases that FlowDown set aside earlier are deleted too."
    private static let withOldData = plain + " The data an earlier version of FlowDown kept on this device is deleted too."
    private static let withBoth = plain + " The data an earlier version of FlowDown kept on this device and the databases FlowDown set aside are deleted too."
    private static let oneMissing = "The old data still has 1 conversation that is not in this version. It can't be recovered after this."
    private static let manyMissing = "The old data still has %lld conversations that are not in this version. They can't be recovered after this."
    private static let unreadable = "The old data can't be read. Conversations in it may not be in this version, and they can't be recovered after this."
    private static let forDeleteOldData = "This deletes the data an earlier version of FlowDown kept on this device and in iCloud. It can't be undone. Devices still using an earlier version of FlowDown will no longer see this data. Your data in this version is not affected."
    private static let unread = "Anything other devices added with an earlier version of FlowDown since you erased all data has not been moved to this version and will be deleted too."
    private static let forDeviceOnly = "This deletes the data an earlier version of FlowDown kept on this device. It can't be undone. Your data in this version is not affected."
    private static let stillInICloud = "The data an earlier version of FlowDown kept in iCloud is still there. To delete it, use Delete Old Data in Maintenance."

    private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key)) }

    // MARK: The Old Database Goes

    @Test @MainActor
    func `Erase All Data deletes the old database, nothing comes back, and Delete Old Data is still there for iCloud`() async throws {
        try await SyncedDevice.with("old-erased", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud && device.conversationIds(in: area) == OldAppData.chatIds)
            try #require(Self.hasOldDatabase(device))
            try await DataMaintenance.eraseAllData()
            #expect(!Self.hasOldDatabase(device))
            #expect(Self.footerWhenFinished() == Self.text(Self.stillInICloud))

            await device.settle()
            await device.startAgain()
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
            #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds))
            #expect(device.modelFiles(in: area).isEmpty && ModelManager.shared.cloudModels.value.isEmpty)

            try await Self.withPage(device) { page, deletedZones, defaults in
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await Self.askAndDelete(page, Self.text(Self.unread) + "\n\n" + Self.text(Self.forDeleteOldData))
                #expect(deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
                #expect(page.deleteLegacyDataContainer?.isHidden == true)
            }
        }
    }

    @Test @MainActor
    func `while a conversation cannot be erased the old database stays, and goes with the next try`() async throws {
        try await SyncedDevice.with("old-last", oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            let area = try await device.launch()
            let package = try #require(FDConvStore.existingPackage(conversationId: OldAppData.chatIds[0], root: area.conversationsURL))
            defer { E.setLocked(false, ["": package]) }
            E.setLocked(true, ["": package])
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            #expect(device.conversationIds(in: area) == [OldAppData.chatIds[0]])
            #expect(Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .failed(left: 1))
            DeletionKind.everything.leave()
            #expect(DataEraser.shared.latest?.step == .failed(left: 1), "this can still be erased")

            E.setLocked(false, ["": package])
            try await DataEraser.shared.retry()
            #expect(device.conversationIds(in: area).isEmpty)
            #expect(!Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .finished)
        }
    }

    enum Closed: CaseIterable, Sendable {
        case afterTheTap, halfway, whileTheOldDatabaseGoes
        /// Opened again with iCloud, which was not there before.
        case afterTheTapThenICloud, halfwayThenICloud

        var isThenICloud: Bool { [.afterTheTapThenICloud, .halfwayThenICloud].contains(self) }
    }

    @Test(arguments: Closed.allCases) @MainActor
    func `closed before the end, the next launch deletes the old database, too`(_ closed: Closed) async throws {
        try await E.withChats(6, "old-\(closed)", isSynced: closed.isThenICloud, isSignedIn: false) { device, local, old in
            let disk: E.Disk
            if [.afterTheTap, .afterTheTapThenICloud].contains(closed) {
                disk = try await E.closedAfterTheTap(device)
            } else {
                disk = try await Self.closedHalfway(device, old)
            }
            let list = EraseRecordStore.fileURL(for: local)
            var wasBack = false
            await device.startAgain {
                disk.putBack()
                wasBack = Self.hasOldDatabase(device)
                if closed == .whileTheOldDatabaseGoes {
                    let database = AppEnvironment.current.legacyDatabase
                    try? Data("rest".utf8).write(to: URL(fileURLWithPath: database.databaseLocation.path + "-wal"))
                    try? FileManager.default.removeItem(at: database.databaseLocation)
                    AppEnvironment.lookAgainForLegacyDatabase()
                }
                if closed.isThenICloud {
                    device.account.withLock { $0 = .init(container: device.sandbox.container, token: DataAreaSandbox.tokenA) }
                }
            }
            try disk.check()
            try #require(wasBack)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !F.exists(list) }
            await device.settle()
            let area = try #require(FDConvDataArea.activeArea)
            try #require(area.kind == (closed.isThenICloud ? .iCloud : .local))
            #expect(old.left(in: area).isEmpty && old.left(in: local).isEmpty)
            #expect(!Self.hasOldDatabase(device))
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `an old database that cannot be removed goes with the next launch`(isSynced: Bool) async throws {
        try await E.withChats(2, "old-locked-\(isSynced)", isSynced: isSynced) { device, area, old in
            let database = ["": AppEnvironment.current.legacyDatabase.databaseLocation], list = EraseRecordStore.fileURL(for: area)
            defer { E.setLocked(false, database) }
            E.setLocked(true, database)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            #expect(DataEraser.shared.latest?.step == .failed(left: 0))
            let new = ConversationManager.shared.createNewConversation().id.lowercased()
            await device.settle()
            for _ in 1 ... 2 {
                #expect(Self.hasOldDatabase(device) && F.exists(list))
                await DataEraser.shared.resetForTesting()
                await device.startAgain()
                await device.settle()
                #expect(DataEraser.shared.latest?.step == .failed(left: 0))
            }

            E.setLocked(false, database)
            await DataEraser.shared.resetForTesting()
            await device.startAgain()
            await device.settle()
            #expect(!Self.hasOldDatabase(device) && !F.exists(list))
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(old.left(in: area).isEmpty && device.conversationIds(in: area).contains(new))
        }
    }

    // MARK: One That Cannot Be Read

    enum Damage: CaseIterable, Sendable { case header, pages }

    @Test(arguments: Damage.allCases) @MainActor
    func `the question of Erase All Data says that the old database cannot be read, and it goes`(_ damage: Damage) async throws {
        try await SyncedDevice.with("old-unreadable-\(damage)", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            try Self.damage(damage)
            let area = try await device.launch()
            try #require(device.conversationIds(in: area).isEmpty)
            let first = Self.text(Self.unreadable) + "\n\n"
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == first + Self.text(Self.withOldData))
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: true) == first + Self.text(Self.withBoth))
            try await Self.withPage(device) { page, _, _ in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false, "it says so first, too")
            }

            try await DataMaintenance.eraseAllData()
            await device.settle()
            #expect(!Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.plain))
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `an old database that cannot be read any more goes with Delete Old Data once the question said so`(isSignedOut: Bool) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-unreadable-now-\(isSignedOut)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            if isSignedOut { cloud.signIn(nil) }
            let area = try await isSignedOut ? Self.launchSignedOut(device, isSynced: true) : device.launch()
            try Self.damage(.pages)
            await device.startAgain()
            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                await #expect(throws: LegacyDataCleanupError.notChecked) { try await page.performLegacyDataDeletion() }
                #expect(Self.hasOldDatabase(device) && deletedZones() == 0, "nobody was told")
                await device.startAgain()

                let (message, asked) = await LegacyDataCleanup.confirmation()
                #expect(message == Self.text(Self.unreadable) + "\n\n" + Self.text(isSignedOut ? Self.forDeviceOnly : Self.forDeleteOldData))
                #expect(asked == .init(isOnlyForDevice: isSignedOut, isDatabaseUnreadable: true))
                let run = OldDataDeletionRun.shared, reads = cloud.reads
                defer { run.endFinished() }
                await run.start(onOwnPage: true, asked: asked) { try await page.performLegacyDataDeletion() }?.value
                await device.settle()
                #expect(!run.hasFailed && !Self.hasOldDatabase(device))
                #expect(deletedZones() == (isSignedOut ? 0 : 1) && LegacyDataCleanup.isDeleted(defaults: defaults) == !isSignedOut)
                #expect((cloud.reads > reads) == !isSignedOut, "what is in iCloud is moved before it goes")
                #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            }
        }
    }

    @Test @MainActor
    func `an old database that can be read again is gone through before it goes`() async throws {
        try await SyncedDevice.with("old-readable-again", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let added = try Self.write5x(on: device)
            let good = try Self.damage(.header)
            let (_, asked) = await LegacyDataCleanup.confirmation()
            try #require(asked.isDatabaseUnreadable)
            try good.write(to: AppEnvironment.current.legacyDatabase.databaseLocation)
            try await Self.withPage(device) { page, deletedZones, _ in
                let run = OldDataDeletionRun.shared
                defer { run.endFinished() }
                await run.start(onOwnPage: true, asked: asked) { try await page.performLegacyDataDeletion() }?.value
                await device.settle()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1)
                #expect(device.conversationIds(in: area).contains(added))
            }
        }
    }

    // MARK: The Old Database Stays

    @Test @MainActor
    func `the old data of another account stays, and is there when that one signs in`() async throws {
        try await SyncedDevice.with("old-of-another", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            // Only in the old database.
            let notMoved = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } }
            let first = try await device.launch()
            try #require(first.kind == .iCloud && device.conversationIds(in: first) == [OldAppData.chatIds[1]])

            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud && other.identity != first.identity)
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.plain))
            try await DataMaintenance.eraseAllData()
            await device.settle()
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(Self.hasOldDatabase(device))

            DataAreaMigrationCoordinator.shared.itemFailureHook = nil
            let back = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            await device.startAgain()
            #expect(device.conversationIds(in: back) == OldAppData.chatIds)
            #expect(device.titlesInApp == OldAppData.chatTitles)
        }
    }

    enum LeftByAnother: CaseIterable, Sendable { case moved, notAllMoved, damaged }

    @Test(arguments: LeftByAnother.allCases) @MainActor
    func `Delete Old Data leaves the old database of another account, which can still delete it itself`(_ left: LeftByAnother) async throws {
        typealias History = EraseInterruptedTests.LateHistory
        let cloud = Cloud(history: History.delta)
        try await SyncedDevice.with("old-delete-of-another-\(left)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let notMoved = OldAppData.chatIds[0]
            if left == .notAllMoved { DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } } }
            let first = try await device.launch()
            try #require(first.kind == .iCloud && device.conversationIds(in: first).contains(notMoved) == (left != .notAllMoved))
            DataAreaMigrationCoordinator.shared.itemFailureHook = nil
            if left == .damaged { try Self.damage(.pages) }

            cloud.signIn("user-2")
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            await device.settle()
            try #require(other.kind == .iCloud && device.conversationIds(in: other) == [History.id])
            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                var shown: [DeletionViewState] = []
                let progress = DeletionKind.oldData.viewState.sink { $0.map { shown.append($0) } }
                defer { progress.cancel() }
                try await Self.askAndDelete(page, Self.text(Self.forDeleteOldData))
                await device.settle()
                #expect(Self.hasOldDatabase(device) && deletedZones() == 1)
                #expect(Self.stepsWhenDone() == [.check, .previousCloud])
                #expect(!shown.contains { $0.rows.contains { $0.kind == .device && $0.status != .pending } })
                #expect(!shown.contains { $0.subtitle.contains(String(localized: "The data an earlier version of FlowDown kept on this device and in iCloud is being deleted. Your data in this version is not affected.")) })
                for _ in 1 ... 2 {
                    await Self.look(page)
                    #expect(page.deleteLegacyDataContainer?.isHidden == true, "nothing is left that this account may delete")
                    await device.startAgain()
                    await device.settle()
                }

                cloud.signIn("user-1")
                let back = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
                await device.settle()
                try #require(back.identity == first.identity && device.conversationIds(in: back) == (OldAppData.chatIds + [History.id]).sorted())
                await Self.look(page)
                #expect(page.reimportICloudContainer?.isHidden == false)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                let isUnreadable = left == .damaged
                try await Self.askAndDelete(page, (isUnreadable ? Self.text(Self.unreadable) + "\n\n" : "") + Self.text(Self.forDeleteOldData))
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 2 && LegacyDataCleanup.isDeleted(defaults: defaults))
                #expect(Self.stepsWhenDone() == [.check, .device, .previousCloud])
                #expect(page.deleteLegacyDataContainer?.isHidden == true)
            }
        }
    }

    @Test @MainActor
    func `another account without old data of its own is not offered to delete any`() async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-only-of-another", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            try await Self.withPage(device) { page, deletedZones, _ in
                cloud.signIn("user-2")
                _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
                await device.settle()
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == true)

                cloud.signIn("user-1")
                _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
                await device.settle()
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1)
            }
        }
    }

    /// With iCloud Drive off nothing says whether the person signed in is the one whose database it is.
    @Test @MainActor
    func `without iCloud Drive Delete Old Data leaves the old database of an account`() async throws {
        typealias History = EraseInterruptedTests.LateHistory
        let cloud = Cloud(history: History.delta)
        try await SyncedDevice.with("old-without-drive", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            cloud.signIn("user-2")
            let local = try await device.changeAccount(container: nil, token: nil)
            await device.settle()
            try #require(local.kind == .local && !device.conversationIds(in: local).contains(History.id))
            try await Self.withPage(device) { page, deletedZones, _ in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == true, "nothing was moved here")
                DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
                try await Self.migrateData(on: device, until: .finished)
                try #require(device.conversationIds(in: local).contains(History.id))
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await Self.askAndDelete(page, Self.text(Self.forDeleteOldData))
                #expect(Self.hasOldDatabase(device) && deletedZones() == 1)
                #expect(Self.stepsWhenDone() == [.check, .previousCloud])
                #expect(page.deleteLegacyDataContainer?.isHidden == true)

                // The next one has old iCloud data of their own.
                func areRowsHidden() -> [Bool?] { [page.reimportICloudContainer, page.deleteLegacyDataContainer].map { $0?.isHidden } }
                for (user, isHidden) in [("user-3", false), ("user-2", true)] {
                    cloud.signIn(user)
                    await Self.look(page)
                    #expect(areRowsHidden() == [isHidden, isHidden], "\(user)")
                }
                DataAreaSyncStatusMonitor.shared.accountStatusProbe = { .available }
                cloud.isSlow = true
                await Self.look(page)
                #expect(areRowsHidden() == [false, false], "it may be anybody")
                cloud.isSlow = false
                cloud.signIn("user-3")
                try await Self.askAndDelete(page, Self.text(Self.forDeleteOldData))
                #expect(Self.hasOldDatabase(device) && deletedZones() == 2 && areRowsHidden() == [true, true])

                cloud.signIn("user-1")
                _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
                await device.settle()
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                #expect(!Self.hasOldDatabase(device))
            }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `what 5 x writes after the tap keeps the old database, until everything is erased once more`(isClosed: Bool) async throws {
        try await E.withChats(4, "old-written-\(isClosed)", isSynced: false) { device, area, old in
            if isClosed {
                let disk = try await Self.closedHalfway(device, old)
                var written: Result<String, any Error> = .success("")
                await device.startAgain {
                    disk.putBack()
                    written = Result { try Self.write5x(on: device) }
                }
                try disk.check()
                _ = try written.get()
            } else {
                let hold = E.Hold(at: old, after: 1)
                defer { hold.end() }
                let erase = Task { try await DataMaintenance.eraseAllData() }
                try await hold.reached()
                try Self.write5x(on: device)
                hold.end()
                await #expect(throws: OldDatabaseKept.self) { try await erase.value }
            }
            await device.settle()
            #expect(old.left(in: area).isEmpty)
            #expect(Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .failed(left: 0))
            _ = try? await DataEraser.shared.retry()
            #expect(Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .failed(left: 0))

            if isClosed {
                // What only the closed app knew.
                await DataEraser.shared.resetForTesting()
            } else {
                // "Later".
                DeletionPage(flow: MigrationFlow(entry: .deletion(.everything)), kind: .everything).handleAction(.dismissLater)
                #expect(DataEraser.shared.latest == nil)
            }
            await device.startAgain()
            #expect(DataEraser.shared.latest == nil, "nothing is said or tried any more")
            #expect(Self.hasOldDatabase(device))
            try await DataMaintenance.eraseAllData()
            #expect(!Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .finished)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `what 5 x wrote after the tap is counted and stays where it is, and Delete Old Data gets to its end`(isSynced: Bool) async throws {
        try await E.withChats(4, "old-written-kept", isSynced: isSynced, puller: Cloud()) { device, area, old in
            let hold = E.Hold(at: old, after: 1)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let added = try Self.write5x(on: device)
            hold.end()
            await #expect(throws: OldDatabaseKept.self) { try await erase.value }
            DeletionKind.everything.leave()
            await device.startAgain()
            #expect(old.left(in: area).isEmpty)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1, "what was erased is not counted")

            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                await #expect(throws: LegacyDataCleanupError.notChecked) { try await page.performLegacyDataDeletion() }
                #expect(Self.hasOldDatabase(device) && deletedZones() == 0, "nobody was told")

                DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
                try await Self.migrateData(on: device, until: .finished)
                #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds + [added]))
                #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1)
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)

                try await Self.askAndDelete(page, Self.text(Self.oneMissing) + "\n\n" + Self.text(Self.forDeleteOldData))
                await device.settle()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
            }
        }
    }

    @Test @MainActor
    func `what was erased with sync off does not reach iCloud with Migrate Data once 5 x wrote to the old database`() async throws {
        try await SyncedDevice.with("old-written-then-synced", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            let local = try await device.launch()
            try #require(local.kind == .local && device.conversationIds(in: local) == OldAppData.chatIds)
            try await device.eraseKeepingOldDatabase()
            // A new one, and a message in an old one: 5.x does not change the date of the conversation then.
            let added = try Self.write5x(on: device, alsoIn: OldAppData.chatIds[0])
            await device.startAgain()
            let area = try await device.setSync(true)
            try #require(area.kind == .iCloud)
            await device.settle()
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 2)

            DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
            try await Self.migrateData(on: device, until: .finished)
            await device.startAgain()
            for area in [area, local] {
                #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds + [added]))
                #expect(device.modelFiles(in: area).isEmpty && Set(area.deletionMarkers().map(\.url.lastPathComponent)).isDisjoint(with: OldAppData.chatIds))
            }
            #expect(ModelManager.shared.cloudModels.value.isEmpty && MCPService.shared.servers.value.isEmpty)

            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await Self.askAndDelete(page, String(format: Self.text(Self.manyMissing), 2) + "\n\n" + Self.text(Self.forDeleteOldData))
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
                #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds + [added]))
            }
        }
    }

    @Test @MainActor
    func `an old database with nothing new in it that is only dated later goes with Delete Old Data, and nothing is counted`() async throws {
        try await SyncedDevice.with("old-dated-later", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            try await device.eraseKeepingOldDatabase()
            let file = AppEnvironment.current.legacyDatabase.databaseLocation
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            await device.startAgain()
            try await Self.withPage(device) { page, deletedZones, _ in
                await Self.look(page)
                try await Self.askAndDelete(page, Self.text(Self.unread) + "\n\n" + Self.text(Self.forDeleteOldData))
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1)
            }
        }
    }

    @Test @MainActor
    func `one that 5 x made after the old database was deleted is counted, and stays there with Migrate Data`() async throws {
        try await SyncedDevice.with("old-new-one", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try await DataMaintenance.eraseAllData()
            await device.settle()
            try #require(!Self.hasOldDatabase(device))
            var written: Result<String, any Error> = .success("")
            await device.startAgain {
                written = Result { try Self.write5x(on: device) }
                AppEnvironment.lookAgainForLegacyDatabase()
            }
            await device.settle()
            let added = try written.get()
            let counted = Self.text(Self.oneMissing) + "\n\n" + Self.text(Self.withOldData)
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == counted)

            DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
            try await Self.migrateData(on: device, until: .finished)
            #expect(!device.conversationIds(in: area).contains(added))
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == counted)

            try await DataMaintenance.eraseAllData()
            #expect(!Self.hasOldDatabase(device))
        }
    }

    // MARK: A Move That Stopped Half-Way

    enum HalfMoved: CaseIterable, Sendable { case emptyPackage, noPackage, notDownloaded, deletedInTheApp, wholeByNow }

    @Test(arguments: HalfMoved.allCases) @MainActor
    func `one that was only half moved is counted once, as nothing else has all of it`(_ halfMoved: HalfMoved) async throws {
        try await SyncedDevice.with("old-half-\(halfMoved)", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            let id = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == id { throw CocoaError(.fileWriteUnknown) } }
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == [OldAppData.chatIds[1]])
            try #require(MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).failedConversationIds == [id])
            let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: ConversationTimestamp.milliseconds(of: OldAppData.date))
            switch halfMoved {
            case .emptyPackage, .deletedInTheApp: try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            case .noPackage: break
            case .notDownloaded: try F.placeholder(for: package)
            case .wholeByNow:
                try F.package(id: id, entries: ["a"], root: area.conversationsURL, creationMs: ConversationTimestamp.milliseconds(of: OldAppData.date))
            }
            if halfMoved == .deletedInTheApp {
                ConversationManager.shared.deleteConversation(identifier: id)
                await device.settle()
                try #require(area.deletionMarkers().count == 1)
            }

            let isLost = [.emptyPackage, .noPackage].contains(halfMoved)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == (isLost ? 1 : 0))
            let message = (isLost ? Self.text(Self.oneMissing) + "\n\n" : "") + Self.text(Self.withOldData)
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == message)
        }
    }

    // MARK: No Data Area Is Open

    @Test @MainActor
    func `while no data area is open the question says that the old data cannot be read`() async throws {
        try await SyncedDevice.with("old-no-area", oldDatabase: OldAppData.seed) { device in
            let first = Self.text(Self.unreadable) + "\n\n"
            func check(_ comment: Comment) async {
                #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == nil, comment)
                #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == first + Self.text(Self.withOldData), comment)
                #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: true) == first + Self.text(Self.withBoth), comment)
            }
            FDConvDataArea.clearActiveArea()
            await check("nothing is known yet")
            _ = try await device.launch()
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.withOldData))
            FDConvDataArea.clearActiveArea()
            await check("after it was open")
            device.removeOldDatabase()
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.plain))
        }
    }

    // MARK: Nobody Is Signed In to iCloud

    enum OfAccount: CaseIterable, Sendable { case moved, erased, erasedAndWrittenSince }

    @Test(arguments: OfAccount.allCases) @MainActor
    func `signed out, Delete Old Data leaves the old database of the account alone unless it was erased`(_ before: OfAccount) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-signed-out-of-\(before)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud && device.conversationIds(in: area) == OldAppData.chatIds)
            if before != .moved { try await device.eraseKeepingOldDatabase() }
            if before == .erasedAndWrittenSince { try Self.write5x(on: device) }
            cloud.signIn(nil)
            let local = try await device.changeAccount(container: nil, token: nil)
            try #require(local.kind == .local && device.conversationIds(in: local).filter(OldAppData.chatIds.contains).isEmpty)
            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == (before != .erased))
                guard before != .erased else {
                    try await page.performLegacyDataDeletion()
                    return #expect(!Self.hasOldDatabase(device) && deletedZones() == 0)
                }
                await #expect(throws: LegacyDataCleanupError.oldICloudNotRead) { try await page.performLegacyDataDeletion() }
                #expect(Self.hasOldDatabase(device) && deletedZones() == 0)

                cloud.signIn("user-1")
                _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                if before == .moved {
                    try await page.performLegacyDataDeletion()
                } else {
                    try await Self.askAndDelete(page, Self.text(Self.unread) + "\n\n" + Self.text(Self.oneMissing) + "\n\n" + Self.text(Self.forDeleteOldData))
                }
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
            }
        }
    }

    @Test @MainActor
    func `signed out, Erase All Data deletes the old database and says nothing of iCloud`() async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-signed-out-erase", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await Self.moveEverythingAndSignOut(device, cloud)
            try await DataMaintenance.eraseAllData()
            await device.settle()
            #expect(!Self.hasOldDatabase(device))
            #expect(DataEraser.shared.latest?.step == .finished && Self.footerWhenFinished() == nil)
            try await Self.withPage(device) { page, _, _ in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == true)
            }
        }
    }

    enum Before: CaseIterable, Sendable { case everythingIsMoved, everythingWasErased }

    @Test(arguments: Before.allCases) @MainActor
    func `signed out, Delete Old Data deletes what is on this device, and the rest once somebody is signed in`(_ before: Before) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-signed-out-\(before)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await Self.moveEverythingAndSignOut(device, cloud)
            if before == .everythingWasErased { try await device.eraseKeepingOldDatabase() }
            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                await device.settle()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 0)
                #expect(Self.stepsWhenDone() == [.check, .device])
                #expect(!LegacyDataCleanup.isDeleted(defaults: defaults))
                #expect(page.deleteLegacyDataContainer?.isHidden == true)
                let chats = device.conversationIds(in: area).filter(OldAppData.chatIds.contains)
                #expect(chats == (before == .everythingIsMoved ? OldAppData.chatIds : []))

                cloud.signIn("user-1")
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                #expect(Self.stepsWhenDone() == [.check, .device, .previousCloud])
                #expect(deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
            }
        }
    }

    enum SignsIn: CaseIterable, Sendable { case withSyncOff, withoutICloudDrive, withICloudDrive }

    @Test(arguments: SignsIn.allCases) @MainActor
    func `never signed in, Delete Old Data deletes what is on this device, and the old iCloud history is still read later`(_ signsIn: SignsIn) async throws {
        typealias History = EraseInterruptedTests.LateHistory
        let cloud = Cloud(user: nil, history: History.delta)
        try await SyncedDevice.with("old-never-signed-in-\(signsIn)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let local = try await Self.launchSignedOut(device, isSynced: signsIn != .withSyncOff)
            try await Self.withPage(device) { page, deletedZones, defaults in
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                let reads = cloud.reads, opened = device.oldDatabaseOpenCount
                try await page.performLegacyDataDeletion()
                await device.settle()
                #expect(cloud.reads == reads && deletedZones() == 0)
                #expect(device.oldDatabaseOpenCount > opened, "it was gone through once more")
                #expect(!Self.hasOldDatabase(device) && !LegacyDataCleanup.isDeleted(defaults: defaults))
                #expect(page.deleteLegacyDataContainer?.isHidden == true)
                await device.startAgain()
                await Self.look(page)
                #expect(device.conversationIds(in: local) == OldAppData.chatIds)
                #expect(page.deleteLegacyDataContainer?.isHidden == true)

                cloud.signIn("user-1")
                var area = local
                switch signsIn {
                case .withSyncOff:
                    await Self.look(page)
                    #expect(page.deleteLegacyDataContainer?.isHidden == true, "it is not read yet")
                    try await Self.migrateData(on: device, until: .finished)
                case .withoutICloudDrive: await device.startAgain()
                case .withICloudDrive: area = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
                }
                #expect((area.kind == .iCloud) == (signsIn == .withICloudDrive))
                #expect(device.conversationIds(in: area) == (OldAppData.chatIds + [History.id]).sorted())
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                #expect(deletedZones() == 1 && LegacyDataCleanup.isDeleted(defaults: defaults))
            }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `signed out, Migrate Data that waits for the old iCloud history does not hold up Delete Old Data`(isSynced: Bool) async throws {
        let cloud = Cloud(user: nil)
        try await SyncedDevice.with("old-signed-out-waits-\(isSynced)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launchSignedOut(device, isSynced: isSynced)
            try await Self.withPage(device) { page, deletedZones, _ in
                try await Self.migrateData(on: device, until: .stopped)
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
                try await page.performLegacyDataDeletion()
                await device.settle()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 0)
                #expect(device.conversationIds(in: area) == OldAppData.chatIds)
                #expect(DataAreaMigrationCoordinator.shared.currentSession?.phase == .stopped, "the history is still to be read")
            }
        }
    }

    @Test @MainActor
    func `asked about this device only, nothing in iCloud is deleted, also when somebody signed in meanwhile`() async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-signed-in-meanwhile", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await Self.moveEverythingAndSignOut(device, cloud)
            try await Self.withPage(device) { page, deletedZones, defaults in
                cloud.signIn("user-1")
                let run = OldDataDeletionRun.shared
                defer { run.endFinished() }
                await run.start(onOwnPage: true, asked: .init(isOnlyForDevice: true)) { try await page.performLegacyDataDeletion() }?.value
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 0 && !LegacyDataCleanup.isDeleted(defaults: defaults))
                await Self.look(page)
                #expect(page.deleteLegacyDataContainer?.isHidden == false)
            }
        }
    }

    enum SignedOut: CaseIterable, Sendable { case afterEverythingWasMoved, fromTheBeginning }

    @Test(arguments: SignedOut.allCases) @MainActor
    func `signed out, what cannot be moved from the old database keeps it`(_ signedOut: SignedOut) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-signed-out-left-\(signedOut)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area: any DataArea
            if signedOut == .fromTheBeginning {
                cloud.signIn(nil)
                area = try await Self.launchSignedOut(device, isSynced: true)
                await LegacyDataCleanup.lookWhetherSignedOut()
            } else {
                area = try await Self.moveEverythingAndSignOut(device, cloud)
            }
            let added = try Self.write5x(on: device)
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == added { throw CocoaError(.fileReadUnknown) } }
            try await Self.withPage(device) { page, deletedZones, _ in
                await #expect(throws: LegacyDataCleanupError.self) { try await page.performLegacyDataDeletion() }
                #expect(Self.hasOldDatabase(device) && !device.conversationIds(in: area).contains(added))
                #expect(page.deleteLegacyDataContainer?.isHidden == true)

                DataAreaMigrationCoordinator.shared.itemFailureHook = nil
                await device.startAgain()
                try await page.performLegacyDataDeletion()
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 0)
                #expect(device.conversationIds(in: area).contains(added))
            }
        }
    }

    // MARK: What Is Asked

    @Test @MainActor
    func `the question names what goes, and begins with how many conversations are only in the old data`() async throws {
        try await SyncedDevice.with("old-question", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.withOldData))
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: true) == Self.text(Self.withBoth))

            try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: OldAppData.chatIds[0], root: area.conversationsURL)))
            let missing = Self.text(Self.oneMissing) + "\n\n"
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == missing + Self.text(Self.withOldData))
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: true) == missing + Self.text(Self.withBoth))

            try await DataMaintenance.eraseAllData()
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.plain))
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: true) == Self.text(Self.withSetAside))
        }
    }

    @Test @MainActor
    func `one of the two questions is asked at a time, and not before the person is back in the app`() async throws {
        try await SyncedDevice.with("old-one-question", oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            try await Self.withPage(device) { page, _, _ in
                try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: page) { window, _ in
                    // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                    window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                    var isAway = true
                    page.isAppAwayProvider = { isAway }
                    let row = try #require(page.eraseAllDataRow)
                    await row.actionBlock(page)
                    await row.actionBlock(page)
                    Page.presentDeleteLegacyDataConfirmation(from: page) { _ in }
                    try await Task.sleep(for: .seconds(1))
                    #expect(page.presentedViewController == nil)

                    isAway = false
                    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                    try? await ConvTest.waitUntil(timeout: .seconds(20)) { page.presentedViewController != nil }
                    let asked = page.presentedViewController
                    try await Task.sleep(for: .seconds(1))
                    #expect(asked is AlertViewController && page.presentedViewController === asked && asked?.presentedViewController == nil)
                    page.dismiss(animated: false)
                }
            }
        }
    }

    enum History: CaseIterable, Sendable {
        case erased, erasedWithoutICloudDrive
        /// It is on by now.
        case erasedBeforeICloudDrive
        /// Migrate Data read it once more since.
        case readAgain
        case neverErased, erasedAndSignedOut
        /// What was erased is the history of another account.
        case erasedByAnother
    }

    @Test(arguments: History.allCases) @MainActor
    func `after an erase the question begins with what other devices added since, unless that was read or stays`(_ history: History) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-question-\(history)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            if [.erasedWithoutICloudDrive, .erasedBeforeICloudDrive].contains(history) {
                SyncSettings.setSyncEnabled(false)
                device.account.withLock { $0 = .init(container: nil, token: nil) }
            }
            _ = try await device.launch()
            if history != .neverErased {
                try await DataMaintenance.eraseAllData()
                await device.settle()
            }
            switch history {
            case .erased, .erasedWithoutICloudDrive, .neverErased: break
            case .erasedBeforeICloudDrive: _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            case .readAgain:
                DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
                try await Self.migrateData(on: device, until: .finished)
            case .erasedAndSignedOut:
                cloud.signIn(nil)
                _ = try await device.changeAccount(container: nil, token: nil)
            case .erasedByAnother:
                cloud.signIn("user-2")
                _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            }
            let isSaid = [.erased, .erasedWithoutICloudDrive, .erasedBeforeICloudDrive].contains(history)
            let usual = Self.text(history == .erasedAndSignedOut ? Self.forDeviceOnly : Self.forDeleteOldData)
            for _ in 1 ... 2 {
                #expect(await LegacyDataCleanup.confirmation().message == (isSaid ? Self.text(Self.unread) + "\n\n" : "") + usual)
                await device.startAgain()
                await device.settle()
            }
        }
    }

    /// `isFoundInTime`: the connection is good enough to tell who is signed in without iCloud Drive.
    @Test(arguments: [true, false]) @MainActor
    func `what goes unread is only deleted once the question said so`(isFoundInTime: Bool) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-said-\(isFoundInTime)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await Self.moveEverythingAndSignOut(device, cloud)
            DataAreaSyncStatusMonitor.shared.accountStatusProbe = { .available }
            cloud.signIn("user-1")
            try await DataMaintenance.eraseAllData()
            await device.settle()
            cloud.signIn("user-2")
            let (message, asked) = await LegacyDataCleanup.confirmation()
            #expect(message == Self.text(Self.forDeleteOldData))
            cloud.signIn("user-1")
            cloud.isSlow = !isFoundInTime
            try await Self.withPage(device) { page, deletedZones, defaults in
                let run = OldDataDeletionRun.shared, reads = cloud.reads
                defer { run.forgetResult() }
                await run.start(onOwnPage: true, asked: asked) { try await page.performLegacyDataDeletion() }?.value
                guard case let .failed(error) = run.phase.value else {
                    Issue.record("it was deleted")
                    return
                }
                #expect(error as? LegacyDataCleanupError == .notChecked && run.asksAgain)
                #expect(deletedZones() == 0, "nobody was told")

                // Also for somebody who is never found in time.
                try await Self.askAndDelete(page, Self.text(Self.unread) + "\n\n" + Self.text(Self.forDeleteOldData))
                #expect(deletedZones() == 1 && cloud.reads == reads && LegacyDataCleanup.isDeleted(defaults: defaults))
            }
        }
    }

    @Test @MainActor
    func `somebody who is never found in time and erased nothing is asked as always, and the old data goes`() async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-never-found", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await Self.moveEverythingAndSignOut(device, cloud)
            DataAreaSyncStatusMonitor.shared.accountStatusProbe = { .available }
            cloud.signIn("user-1")
            cloud.isSlow = true
            try await Self.withPage(device) { page, deletedZones, _ in
                try await Self.askAndDelete(page, Self.text(Self.forDeleteOldData))
                #expect(!Self.hasOldDatabase(device) && deletedZones() == 1)
            }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `Try Again asks once more when the question may not have said everything, and not after another error`(isAsked: Bool) async throws {
        try await SyncedDevice.with("old-try-again-\(isAsked)", puller: Cloud(), oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            try await DataMaintenance.eraseAllData()
            await device.settle()
            let run = OldDataDeletionRun.shared, tries = OSAllocatedUnfairLock(initialState: 0)
            defer { run.forgetResult() }
            await run.start(onOwnPage: true) {
                tries.withLock { $0 += 1 }
                throw isAsked ? LegacyDataCleanupError.notChecked : .cloudDeleteFailed
            }?.value
            let page = DeletionPage(flow: MigrationFlow(entry: .deletion(.oldData)), kind: .oldData)
            try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: page) { window, _ in
                // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                #expect(page.viewState?.actionBar == .deletionFailed)
                page.handleAction(.tryAgain)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { page.presentedViewController != nil || tries.withLock { $0 } == 2 }
                let message = (page.presentedViewController as? UIAlertController)?.message
                #expect(message == (isAsked ? Self.text(Self.unread) + "\n\n" + Self.text(Self.forDeleteOldData) : nil))
                #expect(tries.withLock { $0 } == (isAsked ? 1 : 2))
                page.dismiss(animated: false)
            }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `the page does not say that everything is moved first when the old iCloud history is not read`(isErased: Bool) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-page-\(isErased)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            if isErased { try await DataMaintenance.eraseAllData() }
            await device.settle()
            let reads = cloud.reads
            var shown: [DeletionViewState] = []
            let page = DeletionKind.oldData.viewState.sink { $0.map { shown.append($0) } }
            defer { page.cancel() }
            try await Self.withPage(device) { page, deletedZones, _ in
                try await Self.askAndDelete(page, (isErased ? Self.text(Self.unread) + "\n\n" : "") + Self.text(Self.forDeleteOldData))
                #expect(deletedZones() == 1)
            }
            #expect((cloud.reads == reads) == isErased)
            let saysChecking = shown.contains { $0.title == String(localized: "Checking Old Data") }
            let hasCheck = shown.contains { $0.rows.contains { $0.kind == .check } }
            #expect(saysChecking == !isErased && hasCheck == !isErased)
            #expect(shown.last?.title == String(localized: "Old Data Deleted"))
            #expect(shown.last?.rows.map(\.kind) == (isErased ? [] : [.check]) + [.device, .previousCloud])
        }
    }

    // MARK: Erased by an Earlier Version

    enum Again: CaseIterable, Sendable { case eraseAllData, deleteOldData }

    @Test(arguments: Again.allCases) @MainActor
    func `after an erase of an earlier version the old database goes when the person asks again, not before`(_ again: Again) async throws {
        let cloud = Cloud()
        try await SyncedDevice.with("old-before-711-\(again)", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try await device.eraseKeepingOldDatabase()
            for _ in 1 ... 2 {
                await device.startAgain()
                #expect(Self.hasOldDatabase(device))
            }
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false) == Self.text(Self.withOldData))
            let reads = cloud.reads
            switch again {
            case .eraseAllData: try await DataMaintenance.eraseAllData()
            case .deleteOldData:
                try await Self.withPage(device) { page, deletedZones, _ in
                    try await Self.askAndDelete(page, Self.text(Self.unread) + "\n\n" + Self.text(Self.forDeleteOldData))
                    #expect(deletedZones() == 1)
                }
            }
            await device.settle()
            #expect(!Self.hasOldDatabase(device))
            #expect(cloud.reads == reads, "nothing of it is read again")
            #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds))
        }
    }

    @Test @MainActor
    func `an erase an earlier version did not finish goes on without the old database`() async throws {
        try await E.withChats(6, "old-before-711-closed", isSynced: false) { device, area, old in
            let list = EraseRecordStore.fileURL(for: area)
            let disk = try await Self.closedHalfway(device, old)
            var changed: Result<Void, any Error> = .success(())
            await device.startAgain {
                disk.putBack()
                changed = Result {
                    var records = try JSONDecoder().decode([EraseRecord].self, from: Data(contentsOf: list))
                    try #require(records.count == 1 && records[0].oldDatabase != nil)
                    records[0].oldDatabase = nil
                    try JSONEncoder().encode(records).write(to: list)
                }
            }
            try disk.check()
            try changed.get()
            #expect(old.left(in: area).isEmpty && !F.exists(list))
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(Self.hasOldDatabase(device))
        }
    }

    // MARK: Helpers

    /// What 5.x kept in iCloud: `history`, or nothing that is not in the old database. Without a user it cannot be read.
    private final class Cloud: LegacyCloudKitPulling, @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<(user: String?, reads: Int, isSlow: Bool)>
        private let history: LegacyPullDelta

        init(user: String? = "user-1", history: LegacyPullDelta = .init()) {
            state = .init(initialState: (user, 0, false))
            self.history = history
        }

        var reads: Int { state.withLock { $0.reads } }
        func signIn(_ user: String?) { state.withLock { $0.user = user } }

        /// Who is signed in is never found in time, while the history can be read.
        var isSlow: Bool {
            get { state.withLock { $0.isSlow } }
            set { state.withLock { $0.isSlow = newValue } }
        }

        func account(timeout _: TimeInterval) async -> String? { state.withLock { $0.isSlow ? nil : $0.user } }

        /// What was erased is not read, as in `LegacyPullRunner`.
        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            if let user = state.withLock({ $0.user }), request.erasedAccounts.contains(user) {
                var nothing = LegacyPullDelta()
                nothing.account = user
                return .completed(nothing)
            }
            request.onFetching(true)
            defer { request.onFetching(false) }
            return await pull(sinceChangeToken: request.sinceChangeToken, force: request.force, timeout: request.timeout)
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let isSignedOut = state.withLock { state in
                state.reads += 1
                return state.user == nil
            }
            return isSignedOut ? .deferred("signed out") : .completed(history)
        }
    }

    /// The folder: the database is not all of it.
    @MainActor
    private static func hasOldDatabase(_ device: SyncedDevice) -> Bool { F.exists(device.sandbox.folder.appendingPathComponent("Objects.db")) }

    @MainActor
    private static func footerWhenFinished() -> String? {
        var shown: DeletionViewState?
        let page = DeletionKind.everything.viewState.sink { shown = $0 }
        defer { page.cancel() }
        return shown?.footer
    }

    /// Of the page for "Delete Old Data".
    @MainActor
    private static func stepsWhenDone() -> [MigrationStepKind]? {
        DeletionViewState.makeOldData(.done, OldDataDeletionRun.shared.progress.value)?.rows.map(\.kind)
    }

    /// What is on the disk when the app is closed with half of the chats erased.
    @MainActor
    private static func closedHalfway(_ device: SyncedDevice, _ old: E.Old) async throws -> E.Disk {
        let hold = E.Hold(at: old, after: old.count / 2)
        defer { hold.end() }
        let erase = Task { try await DataMaintenance.eraseAllData() }
        try await hold.reached()
        let disk = try E.Disk(of: device)
        hold.end()
        try await erase.value
        return disk
    }

    /// The dates of the file stay, as when the disk is what is damaged. Returns what it was.
    @MainActor @discardableResult
    private static func damage(_ damage: Damage) throws -> Data {
        let database = AppEnvironment.current.legacyDatabase, file = database.databaseLocation, manager = FileManager.default
        database.close()
        let data = try Data(contentsOf: file), date = try manager.attributesOfItem(atPath: file.path)[.modificationDate]
        switch damage {
        case .header: try (Data(repeating: 0xFF, count: 16) + data.dropFirst(16)).write(to: file)
        case .pages: try SetAsideDatabaseAppTests.damagePages(of: file) { _ in true }
        }
        try manager.setAttributes([.modificationDate: #require(date)], ofItemAtPath: file.path)
        return data
    }

    /// The person goes back to 5.x for a new chat. Returns its id.
    @MainActor @discardableResult
    private static func write5x(on device: SyncedDevice, alsoIn old: String? = nil) throws -> String {
        AppEnvironment.current.legacyDatabase.close()
        let database = try SQLiteTestSeeder(databaseDir: device.sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true))
        defer { database.close() }
        let id = "eeee5555-5555-4555-8555-555555555555"
        _ = try database.conversationMake {
            $0.update(\.objectId, to: id)
            $0.update(\.title, to: "Written in 5.x")
        }
        _ = try database.makeMessage(with: id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Written in 5.x")
        }
        if let old {
            _ = try database.makeMessage(with: old) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Written in 5.x, too")
            }
        }
        try database.checkpointAndClose()
        return id
    }

    /// Updated while nobody was signed in to iCloud.
    @MainActor
    private static func launchSignedOut(_ device: SyncedDevice, isSynced: Bool) async throws -> any DataArea {
        SyncSettings.setSyncEnabled(isSynced)
        device.account.withLock { $0 = .init(container: nil, token: nil) }
        let area = try await device.launch()
        try #require(area.kind == .local && device.conversationIds(in: area) == OldAppData.chatIds)
        return area
    }

    @MainActor
    private static func migrateData(on device: SyncedDevice, until phase: MigrationSession.Phase) async throws {
        let coordinator = DataAreaMigrationCoordinator.shared
        coordinator.endFinishedSession()
        coordinator.openSession()
        // One the app itself did not finish is only taken over.
        if coordinator.currentSession?.phase == .stopped { await coordinator.retryFromFlow(isReimport: true) }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { coordinator.currentSession == .init(phase: phase, isRequested: true) }
        await device.settle()
    }

    /// Updated without iCloud Drive, and what 5.x kept in iCloud was moved, too. Then the person signs out.
    @MainActor
    private static func moveEverythingAndSignOut(_ device: SyncedDevice, _ cloud: Cloud) async throws -> any DataArea {
        SyncSettings.setSyncEnabled(false)
        device.account.withLock { $0 = .init(container: nil, token: nil) }
        let area = try await device.launch()
        let coordinator = DataAreaMigrationCoordinator.shared
        try await migrateData(on: device, until: .finished)
        coordinator.endFinishedSession()
        await device.settle()
        try #require(cloud.reads > 0 && device.conversationIds(in: area) == OldAppData.chatIds)
        cloud.signIn(nil)
        return area
    }

    /// Maintenance, where "Delete Old Data" deletes the real folder and only counts the zones it would delete.
    @MainActor
    private static func withPage(
        _ device: SyncedDevice, _ body: @MainActor (Page, _ deletedZones: () -> Int, UserDefaults) async throws -> Void,
    ) async throws {
        let (made, suite) = try StorageUnitTestSupport.makeDefaults("DeleteOldData")
        nonisolated(unsafe) let defaults = made
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = device.sandbox.folder, deleted = OSAllocatedUnfairLock(initialState: 0)
        let page = Page()
        page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
            documentsDirectory: { folder }, fileManager: .default,
            closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
            deleteCloudZone: { deleted.withLock { $0 += 1 } }, defaults: defaults,
            didDeleteDatabase: { AppEnvironment.lookAgainForLegacyDatabase() },
        )
        page.loadViewIfNeeded()
        try await body(page, { deleted.withLock { $0 } }, defaults)
    }

    /// "Delete Old Data" with its question.
    @MainActor
    private static func askAndDelete(_ page: Page, _ text: String) async throws {
        let (message, asked) = await LegacyDataCleanup.confirmation()
        #expect(message == text)
        let run = OldDataDeletionRun.shared
        defer { run.endFinished() }
        await run.start(onOwnPage: true, asked: asked) { try await page.performLegacyDataDeletion() }?.value
        if case let .failed(error) = run.phase.value { throw error }
    }

    /// The page appears.
    @MainActor
    private static func look(_ page: Page) async {
        await LegacyDataCleanup.lookWhetherSignedOut()
        await LegacyDataCleanup.lookWhoIsSignedIn(defaults: page.legacyCleanupDependencies?.defaults ?? .standard)
        page.applyLegacyDataRows(DataAreaMigrationCoordinator.shared.uiSnapshot.value)
    }
}
