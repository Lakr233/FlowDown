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
    func `what was erased before the app was closed does not come back into iCloud when sync is turned on`() async throws {
        try await SyncedDevice.with("erase-closed", oldDatabase: OldAppData.seed) { device in
            let packages = try await Self.packagesWithSyncOff(on: device)
            let support = device.sandbox.directories.applicationSupport
            let halfway = device.sandbox.folder.appendingPathComponent("closed-halfway", isDirectory: true)
            let left = Self.onSecondDeletion(of: packages) { _ in try FileManager.default.copyItem(at: support, to: halfway) }
            defer { DataAreaFiles.accessProbe = nil }
            try await DataMaintenance.eraseAllData()
            DataAreaFiles.accessProbe = nil
            let id = try #require(try left(), "the app was closed after the first conversation was erased")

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
            #expect(device.conversationIds(in: local) == [id])

            let iCloud = try await device.setSync(true)
            try #require(iCloud.kind == .iCloud)
            #expect(device.conversationIds(in: iCloud) == [id], "erased before the app was closed: \(OldAppData.chatIds.filter { $0 != id })")
            #expect(device.titlesInApp.count == 1)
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

    // MARK: Erase All Data With Sync On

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
