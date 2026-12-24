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

    // MARK: Erase All Data With Sync On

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

    /// The previous iCloud cannot be reached at first. It has a conversation no device with 6.0 has.
    private final class LateHistory: LegacyCloudKitPulling, @unchecked Sendable {
        static let id = "99990000-9999-4999-8999-999999999999"
        static let title = "Only In The Previous iCloud"
        private let state = OSAllocatedUnfairLock(initialState: (isAskedFor: false, isOnline: false))

        var isAskedFor: Bool { state.withLock { $0.isAskedFor } }
        func comeOnline() { state.withLock { $0.isOnline = true } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let isOnline = state.withLock { state in
                state.isAskedFor = true
                return state.isOnline
            }
            guard isOnline else { return .deferred("offline") }
            let date = Date().addingTimeInterval(-600)
            var delta = LegacyPullDelta()
            delta.conversations = [LegacyConversationRow(objectId: Self.id, title: Self.title, creation: date, shouldAutoRename: false, modified: date)]
            delta.messages = [LegacyPulledMessage(conversationId: Self.id, row: LegacyMessageRow(
                objectId: UUID().uuidString, creation: date, modified: date, role: Message.Role.user.rawValue, document: "Hello",
            ))]
            return .completed(delta)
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
