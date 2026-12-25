import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// "Erase All Data" and "Reset" that do not get to the end, with the 5.x database still on the device.
@Suite(.serialized, .globalAppState)
struct EraseInterruptedTests {
    // MARK: Erase All Data With Sync Off

    @Test @MainActor
    func `what was to be erased when the app was closed is erased at the next launch, and does not come back into iCloud`() async throws {
        try await SyncedDevice.with("erase-closed", oldDatabase: OldAppData.seed) { device in
            let packages = try await Self.packagesWithSyncOff(on: device)
            let support = device.sandbox.directories.applicationSupport
            let halfway = device.sandbox.folder.appendingPathComponent("closed-halfway", isDirectory: true)
            let left = Self.onSecondDeletion(of: packages) { _ in try FileManager.default.copyItem(at: support, to: halfway) }
            defer { DataAreaFiles.accessProbe = nil }
            try await DataMaintenance.eraseAllData()
            DataAreaFiles.accessProbe = nil
            _ = try #require(try left(), "the app was closed after the first conversation was erased")

            var failure: Error?
            await device.startAgain {
                do {
                    try FileManager.default.removeItem(at: support)
                    try FileManager.default.moveItem(at: halfway, to: support)
                } catch { failure = error }
            }
            if let failure { throw failure }
            let local = try #require(FDConvDataArea.activeArea)
            try #require(local.kind == .local)
            await device.settle()
            #expect(Set(device.conversationIds(in: local)).isDisjoint(with: OldAppData.chatIds))

            let iCloud = try await device.setSync(true)
            try #require(iCloud.kind == .iCloud)
            #expect(Set(device.conversationIds(in: iCloud)).isDisjoint(with: OldAppData.chatIds))
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
        }
    }

    @Test @MainActor
    func `what was erased before the erase failed does not come back into iCloud when sync is turned on`() async throws {
        try await SyncedDevice.with("erase-failed", oldDatabase: OldAppData.seed) { device in
            let packages = try await Self.packagesWithSyncOff(on: device)
            defer { Self.setLocked(false, packages) }
            let left = Self.onSecondDeletion(of: packages) { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: $0.path) }
            defer { DataAreaFiles.accessProbe = nil }
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            DataAreaFiles.accessProbe = nil
            let id = try #require(try left())
            Self.setLocked(false, packages)
            await device.settle()

            let iCloud = try await device.setSync(true)
            try #require(iCloud.kind == .iCloud)
            #expect(device.conversationIds(in: iCloud) == [id], "erased before the erase failed: \(OldAppData.chatIds.filter { $0 != id })")
        }
    }

    @Test @MainActor
    func `when nothing could be erased everything is still there, also what was not moved yet`() async throws {
        try await SyncedDevice.with("erase-refused", oldDatabase: OldAppData.seed) { device in
            let notMoved = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } }
            SyncSettings.setSyncEnabled(false)
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == [OldAppData.chatIds[1]])
            try #require(device.titlesInApp == OldAppData.chatTitles)

            let packages = FDConvStore.packages(root: area.conversationsURL)
            defer { Self.setLocked(false, packages) }
            Self.setLocked(true, packages)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            Self.setLocked(false, packages)
            await device.settle()
            #expect(device.titlesInApp == OldAppData.chatTitles)

            await device.startAgain()
            #expect(try device.conversationIds(in: #require(FDConvDataArea.activeArea)) == OldAppData.chatIds)
            #expect(device.titlesInApp == OldAppData.chatTitles)
        }
    }

    @Test @MainActor
    func `nothing is erased while it cannot be told what is known about the old database`() async throws {
        try await SyncedDevice.with("erase-unreadable", oldDatabase: OldAppData.seed) { device in
            _ = try await Self.packagesWithSyncOff(on: device)
            let record = try OldDatabaseRecordStore.fileURL(for: #require(FDConvDataArea.activeArea))
            try #require(FileManager.default.fileExists(atPath: record.path))
            defer { Self.setReadable(true, record) }
            Self.setReadable(false, record)
            await device.startAgain()
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            await device.settle()

            Self.setReadable(true, record)
            await device.startAgain()
            #expect(try device.conversationIds(in: #require(FDConvDataArea.activeArea)) == OldAppData.chatIds)
            #expect(try OldDatabaseRecordStore.read(from: record)?.isErased == nil)
        }
    }

    @Test @MainActor
    func `what was written and not sent stays in its composer until everything is erased`() async throws {
        try await SyncedDevice.with("erase-draft", oldDatabase: OldAppData.seed) { device in
            let packages = try await Self.packagesWithSyncOff(on: device)
            let id = OldAppData.chatIds[0]
            ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "Not sent yet"))
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            defer { Self.setLocked(false, packages) }
            Self.setLocked(true, packages)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            Self.setLocked(false, packages)
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "Not sent yet")

            try await DataMaintenance.eraseAllData()
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id) == nil)
        }
    }

    @Test @MainActor
    func `a chat that was moved after the models could not be erased goes with the next try`() async throws {
        try await SyncedDevice.with("erase-moved-since", oldDatabase: OldAppData.seed) { device in
            let notMoved = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } }
            SyncSettings.setSyncEnabled(false)
            let area = try await device.launch()
            try #require(area.kind == .local && device.conversationIds(in: area) == [OldAppData.chatIds[1]])
            DataAreaMigrationCoordinator.shared.itemFailureHook = nil

            let models = device.modelFiles(in: area).map { area.modelsURL.appendingPathComponent($0) }
            try #require(models.count == 1)
            defer { Self.setLocked(false, models) }
            Self.setLocked(true, models)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            Self.setLocked(false, models)
            await device.settle()
            _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
            await device.settle()
            try #require(device.conversationIds(in: area) == OldAppData.chatIds)

            try await DataEraser.shared.retry()
            await device.settle()
            #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds))
            #expect(device.modelFiles(in: area).isEmpty)
            await device.startAgain()
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
        }
    }

    /// Between the tap and the first file that goes, replies are ended and Files is waited for. Here it is who is signed in.
    @Test @MainActor
    func `closed right after the tap, everything that was there then is erased at the next launch`() async throws {
        let account = SlowAccount()
        try await SyncedDevice.with("erase-tapped", puller: account, oldDatabase: OldAppData.seed) { device in
            defer { account.answer() }
            let notMoved = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } }
            SyncSettings.setSyncEnabled(false)
            device.account.withLock { $0 = .init(container: nil, token: nil) }
            let area = try await device.launch()
            try #require(area.kind == .local && device.conversationIds(in: area) == [OldAppData.chatIds[1]])

            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { account.isAskedFor }
            let disk = try EraseInBackgroundTests.Disk(of: device)
            account.answer()
            try await erase.value

            await device.startAgain { disk.putBack() }
            try disk.check()
            let opened = try #require(FDConvDataArea.activeArea)
            #expect(Set(device.conversationIds(in: opened)).isDisjoint(with: OldAppData.chatIds))
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
            #expect(device.modelFiles(in: opened).isEmpty && ModelManager.shared.cloudModels.value.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: EraseRecordStore.fileURL(for: opened).path))
            // The launch did not get to its end by itself: the app is as usable as after any other.
            #expect(ConversationManager.shared.files.activeReconciler?.area === opened && SmallFilesCoordinator.shared.activeArea === opened)
            let made = try await EraseInBackgroundTests.Made(on: device, in: opened)
            await made.expectIsThere(on: device, in: opened, isMoved: true)
            await device.startAgain()
            await made.expectIsThere(on: device, in: opened, isMoved: true)
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles), "nor from the old database")
        }
    }

    @Test @MainActor
    func `closed right after the tap and opened with iCloud, nothing that was there then goes into it`() async throws {
        let account = SlowAccount()
        try await SyncedDevice.with("erase-tapped-iCloud", puller: account, oldDatabase: OldAppData.seed) { device in
            defer { account.answer() }
            let notMoved = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == notMoved { throw CocoaError(.fileReadUnknown) } }
            let signedIn = device.account.withLock { now in
                defer { now = .init(container: nil, token: nil) }
                return now
            }
            let area = try await device.launch()
            try #require(area.kind == .local && device.conversationIds(in: area) == [OldAppData.chatIds[1]])

            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { account.isAskedFor }
            let disk = try EraseInBackgroundTests.Disk(of: device)
            account.answer()
            try await erase.value

            await device.startAgain {
                disk.putBack()
                device.account.withLock { $0 = signedIn }
            }
            try disk.check()
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            await device.settle()
            await device.startAgain()
            #expect(Set(device.conversationIds(in: iCloud)).isDisjoint(with: OldAppData.chatIds))
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
            #expect(device.modelFiles(in: iCloud).isEmpty)
        }
    }

    @Test @MainActor
    func `closed right after the tap, the old iCloud history of an account without iCloud Drive counts as erased`() async throws {
        let account = SlowAccount(user: "user-1")
        account.answer()
        try await SyncedDevice.with("erase-tapped-user", puller: account, oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            device.account.withLock { $0 = .init(container: nil, token: nil) }
            _ = try await device.launch()
            let disk = try await EraseInBackgroundTests.closedAfterTheTap(device) { $0.historyUser == "user-1" }

            await device.startAgain { disk.putBack() }
            try disk.check()
            let opened = try #require(FDConvDataArea.activeArea)
            #expect(!FileManager.default.fileExists(atPath: EraseRecordStore.fileURL(for: opened).path))
            #expect(try OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: opened))?.erasedHistoryUsers == ["user-1"])
        }
    }

    @Test @MainActor
    func `closed right after the tap and opened with iCloud, an old iCloud history nobody has read yet is not read into it`() async throws {
        let history = LateHistory()
        try await SyncedDevice.with("erase-tapped-history", puller: history, oldDatabase: OldAppData.seed) { device in
            let signedIn = device.account.withLock { now in
                defer { now = .init(container: nil, token: nil) }
                return now
            }
            let area = try await device.launch()
            try #require(area.kind == .local && history.isAskedFor)
            let disk = try await EraseInBackgroundTests.closedAfterTheTap(device)

            await device.startAgain {
                disk.putBack()
                device.account.withLock { $0 = signedIn }
                history.comeOnline()
            }
            try disk.check()
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            await device.settle()
            await device.startAgain()
            #expect(Set(device.conversationIds(in: iCloud)).isDisjoint(with: OldAppData.chatIds + [LateHistory.id]))
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles + [LateHistory.title]))
        }
    }

    // MARK: Erase All Data With Sync On

    /// Without iCloud no deletion marker says it either.
    @Test(arguments: [true, false]) @MainActor
    func `closed right after the models were erased, the next launch forgets which servers were on and their sign-ins`(isSynced: Bool) async throws {
        try await SyncedDevice.with("erase-servers-\(isSynced)", oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(isSynced)
            let area = try await device.launch()
            let token = isSynced ? DataAreaSandbox.tokenA : nil
            try #require(area.kind == (isSynced ? .iCloud : .local) && MCPService.shared.servers.value.map(\.id) == [OldAppData.serverId])
            let (service, list) = (MCPService.shared, EraseRecordStore.fileURL(for: area))
            let use = {
                for id in [OldAppData.serverId, "of-another-data-area"] {
                    service.setEnabled(true, for: id)
                    device.signIns.setClient(MCPOAuthClientRecord(clientID: "client", tokenEndpointAuthMethod: "none", source: .manual, endpoint: ""), for: id)
                }
                ModelManager.ModelIdentifier.defaultModelForConversation = OldAppData.modelId
            }
            use()
            // Both are asked for the first time once the models are erased.
            let disk = OSAllocatedUnfairLock<URL?>(initialState: nil)
            let support = device.sandbox.directories.applicationSupport, copy = device.sandbox.folder.appendingPathComponent("closed", isDirectory: true)
            let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).sink { _ in
                guard (try? EraseRecordStore.record(for: area, token: token))?.toForget != nil else { return }
                disk.withLock { place in
                    guard place == nil, (try? FileManager.default.copyItem(at: support, to: copy)) != nil else { return }
                    place = copy
                }
            }
            defer { observer.cancel() }
            try await DataMaintenance.eraseAllData()
            observer.cancel()
            #expect(service.enabledServerIDs.value.isEmpty && device.signIns.storedServerIDs().isEmpty, "all of them when it is not closed")
            _ = try #require(disk.withLock { $0 }, "the app was closed right after the models were erased")

            use()
            await device.startAgain {
                try? FileManager.default.removeItem(at: support)
                try? FileManager.default.moveItem(at: copy, to: support)
            }
            #expect(service.enabledServerIDs.value == ["of-another-data-area"])
            #expect(device.signIns.storedServerIDs() == ["of-another-data-area"])
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation != OldAppData.modelId)
            #expect(!FileManager.default.fileExists(atPath: list.path))
        }
    }

    @Test @MainActor
    func `closed while the models are erased, drafts and evaluations of then go at the next launch, and newer ones stay`() async throws {
        try await SyncedDevice.with("erase-drafts", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let models = area.modelsURL.path
            let hold = EraseInBackgroundTests.Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
            defer { hold.end() }
            let probe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = probe }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try EraseInBackgroundTests.Disk(of: device)
            hold.end()
            try await erase.value

            let evaluations = device.sandbox.folder.appendingPathComponent("Evaluations", isDirectory: true)
            let local = device.sandbox.directories.local
            let drafts = local.appendingPathComponent(FDConvStore.replyDraftsFolderName, isDirectory: true)
            func make(_ name: String, in folder: URL, at date: Date) throws -> URL {
                let file = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: file)
                try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: file.path)
                return file
            }
            let then = Date(timeIntervalSinceNow: -3600), since = Date(timeIntervalSinceNow: 60)
            var old: [URL] = [], new: [URL] = []
            await device.startAgain {
                disk.putBack()
                DataMaintenance.evaluationDeleteHandler = { try EvaluationSessionManager(directory: evaluations).deleteAll(notNewerThan: $0) }
                old = [
                    try? make("session-\(UUID().uuidString).json", in: evaluations, at: then),
                    try? make("\(UUID().uuidString.lowercased()).json", in: drafts, at: then),
                    try? make("\(PendingConversationEdits.fileName).corrupt-1", in: local, at: then),
                ].compactMap(\.self)
                new = [
                    try? make("session-\(UUID().uuidString).json", in: evaluations, at: since),
                    try? make("\(UUID().uuidString.lowercased()).json", in: drafts, at: since),
                ].compactMap(\.self)
            }
            try disk.check()
            try #require(old.count == 3 && new.count == 2)
            #expect(old.filter(DataAreaFixtures.exists).map(\.lastPathComponent) == [], "there at the erase")
            #expect(new.allSatisfy(DataAreaFixtures.exists), "made since")
        }
    }

    @Test @MainActor
    func `when nothing could be erased the previous iCloud goes on being read`() async throws {
        let history = LateHistory()
        try await SyncedDevice.with("erase-refused-history", puller: history, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud && device.conversationIds(in: area) == OldAppData.chatIds)
            let state = MigrationStateStore.fileURL(for: area)
            try #require(history.isAskedFor && !MigrationStateStore.read(from: state).legacyPullCompletedOnce)

            let markers = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: LateHistory.id).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
            history.comeOnline()
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path)
            await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
            await device.settle()
            #expect(area.deletionMarkers().isEmpty, "nothing was erased")
            #expect(device.conversationIds(in: area) == (OldAppData.chatIds + [LateHistory.id]).sorted())
            #expect(device.titlesInApp.contains(LateHistory.title))
        }
    }

    @Test @MainActor
    func `erasing again after an erase that was closed halfway marks what is only in the old database as deleted, too`() async throws {
        try await SyncedDevice.with("erase-again", oldDatabase: OldAppData.seed) { device in
            let notMoved = [OldAppData.chatIds[0], OldAppData.modelId, OldAppData.serverId]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if notMoved.contains($0.id) { throw CocoaError(.fileReadUnknown) } }
            let area = try await device.launch()
            try #require(area.kind == .iCloud && device.conversationIds(in: area) == [OldAppData.chatIds[1]])
            try #require(device.modelFiles(in: area).isEmpty)

            // The app was closed right before the first marker.
            try OldDatabaseRecordStore.update(at: OldDatabaseRecordStore.fileURL(for: area)) { record in
                record.isErased = true
                record.erasedArea = area.identity
            }
            await device.startAgain()
            let again = try #require(FDConvDataArea.activeArea)
            try #require(device.conversationIds(in: again) == [OldAppData.chatIds[1]])
            try await DataMaintenance.eraseAllData()
            await device.settle()
            let unmarked = OldAppData.chatIds.filter {
                ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: again.conversationsURL, conversationId: $0)) == nil
            }
            #expect(unmarked.isEmpty)
            #expect(SmallFileStore.hasDeletionMarker(id: OldAppData.modelId, kind: .model, in: again))
            #expect(SmallFileStore.hasDeletionMarker(id: OldAppData.serverId, kind: .mcp, in: again))
        }
    }

    // MARK: Reset

    @Test @MainActor
    func `Reset deletes the old database before anything the next launch would move from it again`() async throws {
        try await SyncedDevice.with("reset-closed", oldDatabase: OldAppData.seed) { device in
            let packages = try await Self.packagesWithSyncOff(on: device)
            let (made, suite) = try StorageUnitTestSupport.makeDefaults("ResetClosed")
            nonisolated(unsafe) let defaults = made
            defer { defaults.removePersistentDomain(forName: suite) }
            let library = device.sandbox.directories.applicationSupport
            let temporary = device.sandbox.folder.appendingPathComponent("tmp", isDirectory: true)
            let database = AppEnvironment.current.legacyDatabase.databaseDir
            let left = OSAllocatedUnfairLock<Int?>(initialState: nil)
            DataMaintenance.resetTargetsProvider = {
                DataMaintenance.ResetTargets(
                    documents: [], library: [library], temporary: temporary, databaseDir: database,
                    defaults: defaults, domain: suite, cleanCaches: {},
                    legacyDatabaseReset: {
                        let count = packages.count { FileManager.default.fileExists(atPath: $0.path) }
                        left.withLock { $0 = count }
                    },
                )
            }
            DataMaintenance.terminationHandler = {}
            await DataMaintenance.reset()
            #expect(left.withLock { $0 } == packages.count, "conversations left when the old database is deleted")
            #expect(packages.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    // MARK: Helpers

    /// No iCloud Drive: who is signed in is asked of CloudKit, which takes its time.
    private final class SlowAccount: LegacyCloudKitPulling, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (isAskedFor: false, hasAnswer: false))
        private let user: String?

        init(user: String? = nil) { self.user = user }

        var isAskedFor: Bool { state.withLock { $0.isAskedFor } }
        func answer() { state.withLock { $0.hasAnswer = true } }

        func account(timeout _: TimeInterval) async -> String? {
            state.withLock { $0.isAskedFor = true }
            while !state.withLock({ $0.hasAnswer }) { try? await Task.sleep(for: .milliseconds(10)) }
            return user
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }
    }

    /// The previous iCloud cannot be reached at first. It has a conversation no device with 6.0 has.
    final class LateHistory: LegacyCloudKitPulling, @unchecked Sendable {
        static let id = "99990000-9999-4999-8999-999999999999"
        static let title = "Only In The Previous iCloud"
        static var delta: LegacyPullDelta {
            let date = Date().addingTimeInterval(-600)
            var delta = LegacyPullDelta()
            delta.conversations = [LegacyConversationRow(objectId: id, title: title, creation: date, shouldAutoRename: false, modified: date)]
            delta.messages = [LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                objectId: UUID().uuidString, creation: date, modified: date, role: Message.Role.user.rawValue, document: "Hello",
            ))]
            return delta
        }

        private let state = OSAllocatedUnfairLock(initialState: (isAskedFor: false, isOnline: false))

        var isAskedFor: Bool { state.withLock { $0.isAskedFor } }
        func comeOnline() { state.withLock { $0.isOnline = true } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let isOnline = state.withLock { state in
                state.isAskedFor = true
                return state.isOnline
            }
            return isOnline ? .completed(Self.delta) : .deferred("offline")
        }
    }

    /// The first launch after the update, with sync off: both old conversations are on this device.
    @MainActor
    private static func packagesWithSyncOff(on device: SyncedDevice) async throws -> [URL] {
        SyncSettings.setSyncEnabled(false)
        let area = try await device.launch()
        try #require(area.kind == .local && device.conversationIds(in: area) == OldAppData.chatIds)
        return FDConvStore.packages(root: area.conversationsURL)
    }

    /// Calls `body` with the last one of `packages` right before it is deleted. What is returned tells its conversation.
    private static func onSecondDeletion(of packages: [URL], _ body: @escaping @Sendable (URL) throws -> Void) -> () throws -> String? {
        let ids = Dictionary(uniqueKeysWithValues: packages.map { ($0.path, FDConvStore.conversationId(ofPackage: $0)) })
        let reached = OSAllocatedUnfairLock<Result<String?, Error>?>(initialState: nil)
        DataAreaFiles.accessProbe = { url in
            let left = packages.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard left.count == 1, url.standardizedFileURL.path == left[0].standardizedFileURL.path else { return }
            reached.withLock { result in
                guard result == nil else { return }
                result = Result {
                    try body(left[0])
                    return ids[left[0].path] ?? nil
                }
            }
        }
        return { try reached.withLock { $0 }?.get() }
    }

    private static func setReadable(_ isReadable: Bool, _ file: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0], ofItemAtPath: file.path)
    }

    private static func setLocked(_ isLocked: Bool, _ packages: [URL]) {
        for package in packages { try? FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: package.path) }
    }
}
