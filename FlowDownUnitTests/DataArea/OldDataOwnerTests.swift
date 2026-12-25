@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The 5.x data that stays on the device after the update. The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct OldDataOwnerTests {
    typealias F = DataAreaFixtures

    private static let chatOfB = "eeee5555-5555-4555-8555-555555555555"

    // MARK: Another iCloud Account

    @Test @MainActor
    func `changing to another iCloud account does not put the old 5.x chats and keys into it`() async throws {
        let result = try await Self.changeAccount("account", signedOutBetween: false)
        #expect(result.chats == [Self.chatOfB], "chats in account B: \(result.chats)")
        #expect(result.models.isEmpty, "models in account B: \(result.models)")
        #expect(result.keys.isEmpty, "keys in account B's iCloud Keychain: \(result.keys)")
    }

    @Test @MainActor
    func `signing out of iCloud and into another account does not put the old 5.x chats and keys into it`() async throws {
        let result = try await Self.changeAccount("account-out", signedOutBetween: true)
        #expect(result.chats == [Self.chatOfB], "chats in account B: \(result.chats)")
        #expect(result.models.isEmpty, "models in account B: \(result.models)")
        #expect(result.keys.isEmpty, "keys in account B's iCloud Keychain: \(result.keys)")
    }

    @Test(arguments: [false, true]) @MainActor
    func `control, without the 5.x database another account gets nothing`(signedOutBetween: Bool) async throws {
        let result = try await Self.changeAccount("account-control", signedOutBetween: signedOutBetween, keepsOldDatabase: false)
        #expect(result.chats == [Self.chatOfB], "chats in account B: \(result.chats)")
        #expect(result.models.isEmpty, "models in account B: \(result.models)")
        #expect(result.keys.isEmpty, "keys in account B's iCloud Keychain: \(result.keys)")
    }

    /// The sidebar of the test host makes a chat when its list is empty, also a moment before a device starts.
    @Test @MainActor
    func `a chat the test host made just before is not in the list of the device`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        ConversationManager.shared.files.made(Conversation.inMemory(id: FDConvStore.newId(), creation: Date()), info: ConversationInfo())
        try await SyncedDevice.with("made-before", oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            #expect(device.titlesInApp == OldAppData.chatTitles)
        }
    }

    private struct AccountB {
        var chats: [String] = []
        var models: [String] = []
        var keys: [String] = []
    }

    /// The updated app starts in account A, then the device changes to account B, which has one chat of its own.
    @MainActor
    private static func changeAccount(_ label: String, signedOutBetween: Bool, keepsOldDatabase: Bool = true) async throws -> AccountB {
        var result = AccountB()
        try await SyncedDevice.with(label, oldDatabase: OldAppData.seed) { device in
            let areaA = try await device.launch()
            try #require(areaA.kind == .iCloud)
            try #require(device.conversationIds(in: areaA) == OldAppData.chatIds)
            try #require(device.modelKeyInICloudKeychain(OldAppData.modelId) == "old-key")
            if !keepsOldDatabase { device.removeOldDatabase() }

            let rootB = device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            try F.package(id: chatOfB, entries: ["b1"], root: rootB)

            if signedOutBetween {
                let local = try await device.changeAccount(container: nil, token: nil)
                try #require(local.kind == .local)
            }
            device.iCloudKeychainOfAnotherAccount()
            let areaB = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(areaB.kind == .iCloud)
            try #require(areaB.conversationsURL.standardizedFileURL.path == rootB.standardizedFileURL.path)
            result = AccountB(chats: device.conversationIds(in: areaB), models: device.modelFiles(in: areaB), keys: device.idsInICloudKeychain)
        }
        return result
    }

    // MARK: Erase All Data

    @Test @MainActor
    func `after Erase All Data the old 5.x chats do not come back when signing out of iCloud`() async throws {
        let result = try await Self.eraseThenSignOut("erase")
        #expect(result.titles.isEmpty, "chats in the app: \(result.titles)")
        #expect(result.packages.isEmpty, "chats on the device: \(result.packages)")
        #expect(result.models.isEmpty, "models on the device: \(result.models)")
        #expect(result.keys.isEmpty, "keys in the Keychain: \(result.keys)")
    }

    @Test @MainActor
    func `control, without the 5.x database nothing comes back after Erase All Data and signing out`() async throws {
        let result = try await Self.eraseThenSignOut("erase-control", keepsOldDatabase: false)
        #expect(result.titles.isEmpty, "chats in the app: \(result.titles)")
        #expect(result.packages.isEmpty, "chats on the device: \(result.packages)")
        #expect(result.models.isEmpty, "models on the device: \(result.models)")
        #expect(result.keys.isEmpty, "keys in the Keychain: \(result.keys)")
    }

    private struct AfterErase {
        var titles: [String] = []
        var packages: [String] = []
        var models: [String] = []
        var keys: [String] = []
    }

    @MainActor
    private static func eraseThenSignOut(_ label: String, keepsOldDatabase: Bool = true) async throws -> AfterErase {
        var result = AfterErase()
        try await SyncedDevice.with(label, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try #require(device.titlesInApp == OldAppData.chatTitles)
            if !keepsOldDatabase { device.removeOldDatabase() }

            try await DataMaintenance.eraseAllData()
            await device.settle()
            try #require(device.titlesInApp.isEmpty, "Erase All Data left \(device.titlesInApp)")
            try #require(device.conversationIds(in: area).isEmpty)
            try #require(device.idsInKeychain.isEmpty)

            let local = try await device.changeAccount(container: nil, token: nil)
            try #require(local.kind == .local)
            result = AfterErase(
                titles: device.titlesInApp, packages: device.conversationIds(in: local),
                models: device.modelFiles(in: local), keys: device.idsInKeychain,
            )
        }
        return result
    }

    // MARK: Reset And Delete iCloud Data

    @Test @MainActor
    func `after Reset and Delete iCloud Data turning sync on does not bring the old history back`() async throws {
        let history = try OldHistory(chats: 2)
        try await SyncedDevice.with("reset", puller: OldHistoryPuller(history: history)) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try #require(device.conversationIds(in: area) == OldHistory.ids(2))
            try #require(history.takeRequests() == ["FlowDownSync:nil", "FlowDownSync:t1"])

            try await DataMaintenance.deleteICloudData(willReset: true)
            try #require(!F.exists(area.rootURL))
            let local = try await device.resetAndStartAgain()
            try #require(local.kind == .local)
            try #require(device.conversationIds(in: local).isEmpty)
            try #require(history.takeRequests().isEmpty)

            let again = try await device.setSync(true)
            try #require(again.kind == .iCloud)
            let requests = history.takeRequests()
            let chats = device.conversationIds(in: again)
            #expect(requests.isEmpty, "requests to the 5.x history: \(requests)")
            #expect(chats.isEmpty, "chats back in iCloud: \(chats)")
        }
    }

    @Test @MainActor
    func `control, Migrate Data still brings the old history after Reset and Delete iCloud Data`() async throws {
        let history = try OldHistory(chats: 2)
        try await SyncedDevice.with("reset-by-hand", puller: OldHistoryPuller(history: history)) { device in
            _ = try await device.launch()
            try await DataMaintenance.deleteICloudData(willReset: true)
            _ = try await device.resetAndStartAgain()
            let again = try await device.setSync(true)
            _ = history.takeRequests()

            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            #expect(!history.takeRequests().isEmpty)
            #expect(device.conversationIds(in: again) == OldHistory.ids(2))
        }
    }

    @Test @MainActor
    func `control, turning sync off and on without a reset does not read the old history again`() async throws {
        let history = try OldHistory(chats: 2)
        try await SyncedDevice.with("reset-control", puller: OldHistoryPuller(history: history)) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == OldHistory.ids(2))
            try #require(history.takeRequests() == ["FlowDownSync:nil", "FlowDownSync:t1"])

            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            let again = try await device.setSync(true)
            try #require(again.kind == .iCloud)
            let requests = history.takeRequests()
            #expect(requests.isEmpty, "requests to the 5.x history: \(requests)")
            #expect(device.conversationIds(in: again) == OldHistory.ids(2))
        }
    }

    // MARK: Erased History

    @Test @MainActor
    func `what 5_x writes to an erased history after Migrate Data read it again is moved before it is deleted`() async throws {
        let history = try OldHistory(chats: 1)
        try await SyncedDevice.with("erased-read-again", puller: OldHistoryPuller(history: history)) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == OldHistory.ids(1))
            try await DataMaintenance.eraseAllData()
            await device.settle()
            _ = history.takeRequests()

            DataAreaMigrationCoordinator.shared.openSession()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { DataAreaMigrationCoordinator.shared.currentSession?.phase == .finished }
            await device.settle()
            try #require(!history.takeRequests().isEmpty)
            DataAreaMigrationCoordinator.shared.endFinishedSession()

            try history.write(chats: 2)
            try await Self.checkOldData()
            await device.settle()
            #expect(!history.takeRequests().isEmpty, "read before it is deleted")
            #expect(device.conversationIds(in: area).contains(OldHistory.ids(2)[1]), "in the app: \(device.titlesInApp)")
        }
    }

    enum AtErase: String, CaseIterable, Sendable { case nobody, another = "user-a", same = "user-b" }

    /// iCloud Drive is off, so nobody gives an identity token, while CloudKit works for who is signed in.
    @Test(arguments: AtErase.allCases) @MainActor
    func `without iCloud Drive only the history of the account signed in at the erase counts as erased`(atErase: AtErase) async throws {
        let history = try OldHistory(chats: 1)
        try await SyncedDevice.with("erased-no-token-\(atErase)", puller: OldHistoryPuller(history: history)) { device in
            SyncSettings.setSyncEnabled(false)
            device.account.withLock { $0 = .init(container: nil, token: nil) }
            history.signIn(atErase == .nobody ? nil : atErase.rawValue)
            let area = try await device.launch()
            try #require(area.kind == .local && history.takeRequests().isEmpty)
            try await DataMaintenance.eraseAllData()
            await device.settle()

            history.signIn(AtErase.same.rawValue)
            try await Self.checkOldData()
            await device.settle()
            #expect(history.takeRequests().isEmpty == (atErase == .same))
            #expect(device.conversationIds(in: area).contains(OldHistory.ids(1)[0]) == (atErase != .same))
        }
    }

    /// 709 and 710 kept an empty entry for it, and not whose history it was.
    @Test(arguments: [true, false]) @MainActor
    func `after an erase of 709 without iCloud Drive only a history this device has never read is read again`(wasRead: Bool) async throws {
        let history = try OldHistory(chats: 1, hasModel: true)
        try await SyncedDevice.with("erased-by-709-\(wasRead)", puller: OldHistoryPuller(history: history)) { device in
            SyncSettings.setSyncEnabled(false)
            device.account.withLock { $0 = .init(container: nil, token: nil) }
            let area = try await device.launch()
            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            try #require(device.modelFiles(in: area).count == 1)
            try await DataMaintenance.eraseAllData()
            await device.settle()
            try #require(device.modelFiles(in: area).isEmpty)
            try OldDatabaseRecordStore.update(at: OldDatabaseRecordStore.fileURL(for: area)) {
                ($0.erasedHistories, $0.erasedHistoryUsers) = ([Data()], nil)
            }
            _ = history.takeRequests()

            if !wasRead { history.signIn("user-b") }
            try await Self.checkOldData()
            await device.settle()
            #expect(history.takeRequests().isEmpty == wasRead)
            #expect(device.modelFiles(in: area).isEmpty == wasRead)
        }
    }

    @Test @MainActor
    func `when another account signs in while the old data is checked nothing is deleted, also without iCloud Drive`() async throws {
        let history = try OldHistory(chats: 1)
        try await SyncedDevice.with("checked-of-another", puller: OldHistoryPuller(history: history), oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            device.account.withLock { $0 = .init(container: nil, token: nil) }
            _ = try await device.launch()
            // With sync off the history is read only when the person wants it, and the row for the deletion is there after that.
            DataAreaMigrationCoordinator.shared.endFinishedSession()
            DataAreaMigrationCoordinator.shared.openSession()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { DataAreaMigrationCoordinator.shared.currentSession?.phase == .finished }
            DataAreaMigrationCoordinator.shared.endFinishedSession()
            await device.settle()
            try #require(!history.takeRequests().isEmpty)
            history.signIn("user-a", andOnceRead: "user-b")
            let deleted = OSAllocatedUnfairLock(initialState: 0)
            let (made, suite) = try StorageUnitTestSupport.makeDefaults("CheckedOfAnother")
            nonisolated(unsafe) let defaults = made
            defer { defaults.removePersistentDomain(forName: suite) }
            let folder = device.sandbox.folder, database = AppEnvironment.current.legacyDatabase.databaseLocation
            let dependencies = LegacyDataCleanup.Dependencies(
                documentsDirectory: { folder }, fileManager: .default, closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: { deleted.withLock { $0 += 1 } }, defaults: defaults,
            )
            await #expect(throws: LegacyDataCleanupError.notChecked) {
                try await SettingController.SettingContent.MaintenanceController.deleteLegacyData(using: dependencies)
            }
            #expect(F.exists(database) && deleted.withLock { $0 } == 0)
            #expect(!history.takeRequests().isEmpty)
        }
    }

    @Test
    func `the mark of an earlier version still counts after the history of another account was erased`() throws {
        let (a, b) = (DataAreaSandbox.tokenA, DataAreaSandbox.tokenB)
        let areaOfA = DataAreaChooser.identity(token: a), areaOfB = DataAreaChooser.identity(token: b)
        var record = OldDatabaseRecord()
        (record.isErased, record.erasedArea) = (true, areaOfA)
        #expect(record.isHistoryErased(area: areaOfA, token: a) && !record.isHistoryErased(area: areaOfB, token: b))
        record.noteErasedHistory(token: b)
        record = try JSONDecoder().decode(OldDatabaseRecord.self, from: JSONEncoder().encode(record))
        #expect(record.isHistoryErased(area: areaOfA, token: a) && record.isHistoryErased(area: areaOfB, token: b))

        record.forgetErasedHistory(area: areaOfA, token: a)
        #expect(!record.isHistoryErased(area: areaOfA, token: a) && record.isHistoryErased(area: areaOfB, token: b))

        // What versions 709 and 710 kept for nobody.
        var nobody = OldDatabaseRecord()
        nobody.erasedHistories = [Data()]
        #expect(!nobody.isHistoryErased(area: LocalDataArea.identity, token: nil) && !nobody.isHistoryErased(area: areaOfA, token: a))
        #expect(nobody.erasedUsers(token: nil, known: ["user-a"]) == ["user-a"] && nobody.erasedUsers(token: a, known: ["user-a"]).isEmpty)
        nobody.forgetErasedHistory(area: LocalDataArea.identity, token: nil)
        #expect(nobody.erasedUsers(token: nil, known: ["user-a"]).isEmpty)
    }

    private static func checkOldData() async throws {
        try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
        }
    }

    /// The 5.x CloudKit zone of one person, one chat per batch; the token after batch `n` is `"t<n>"`. Never the real CloudKit.
    private final class OldHistory: LegacyZoneFetching, @unchecked Sendable {
        private struct Contents {
            var batches: [LegacyFetchedBatch] = []
            var user: String? = "user-a"
            var nextUser: String?
        }

        private let contents = OSAllocatedUnfairLock(uncheckedState: Contents())
        private let requests = OSAllocatedUnfairLock(initialState: [String]())

        static func ids(_ count: Int) -> [String] { (1 ... count).map { "d0d0d0d\($0)-0000-4000-8000-000000000000" } }

        var user: String? { contents.withLockUnchecked { $0.user } }

        /// Nil: nobody. `next` is signed in from when everything is read.
        func signIn(_ user: String?, andOnceRead next: String? = nil) {
            contents.withLockUnchecked { ($0.user, $0.nextUser) = (user, next) }
        }

        func wasRead() {
            contents.withLockUnchecked { contents in contents.nextUser.map { contents.user = $0 } }
        }

        init(chats: Int, hasModel: Bool = false) throws { try write(chats: chats, hasModel: hasModel) }

        func write(chats: Int, hasModel: Bool = false) throws {
            var batches = try Self.ids(chats).enumerated().map { index, id in
                let conversation = Conversation(deviceId: "other-device")
                conversation.update(\.objectId, to: id)
                conversation.update(\.title, to: "Old history \(index + 1)")
                conversation.update(\.creation, to: OldAppData.date)
                conversation.update(\.modified, to: OldAppData.date)
                let record = try LegacyCloudKitTestRecord.serverRecord(for: conversation, tableName: Conversation.tableName).legacyFetched
                return LegacyFetchedBatch(records: [record])
            }
            if hasModel {
                let model = try LegacyCloudKitTestRecord.serverRecord(for: OldAppData.model(), tableName: CloudModel.tableName).legacyFetched
                batches.append(LegacyFetchedBatch(records: [model]))
            }
            contents.withLockUnchecked { $0.batches = batches }
        }

        func takeRequests() -> [String] {
            requests.withLock { list in
                defer { list = [] }
                return list
            }
        }

        func prepare(timeout _: TimeInterval) async throws -> String {
            guard let user else { throw URLError(.userAuthenticationRequired) }
            return user
        }

        func fetchBatch(zone: String, token: Data?, policy _: LegacyPullTimeoutPolicy, startedAt _: Date) async -> LegacyZoneFetchOutcome {
            let name = token.map { String(decoding: $0, as: UTF8.self) }
            requests.withLock { $0.append("\(zone):\(name ?? "nil")") }
            let done = name.flatMap { Int($0.dropFirst()) } ?? 0
            let batches = contents.withLockUnchecked { $0.batches }
            guard done < batches.count else {
                return .batch(LegacyFetchedBatch(), token: token ?? Data("t0".utf8), moreComing: false, undelivered: [])
            }
            return .batch(batches[done], token: Data("t\(done + 1)".utf8), moreComing: done + 1 < batches.count, undelivered: [])
        }
    }

    private struct OldHistoryPuller: LegacyCloudKitPulling {
        let history: OldHistory

        func account(timeout _: TimeInterval) async -> String? { history.user }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            .deferred("not used")
        }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            let result = await LegacyPullRunner(
                zoneNames: ["FlowDownSync"],
                fetcher: history,
                policy: LegacyPullTimeoutPolicy(inactivityTimeout: request.timeout),
                stageFolder: request.stageFolder,
                force: request.force,
                completedAccounts: request.completedAccounts,
                erasedAccounts: request.erasedAccounts,
                onFetching: request.onFetching,
            ).run()
            history.wasRead()
            return result
        }
    }
}
