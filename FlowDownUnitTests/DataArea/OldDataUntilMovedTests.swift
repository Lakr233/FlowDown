import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

/// The 5.x data stays, and is moved to the end, as long as something of it is not whole in this version.
@Suite(.serialized, .globalAppState)
struct OldDataUntilMovedTests {
    private struct NothingInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .completed(LegacyPullDelta()) }
    }

    private static let chats = OldAppData.chatIds

    // MARK: Signing Out And In Again

    /// `otherBytes`: the system archives the token of the same account anew.
    @Test(arguments: [false, true]) @MainActor
    func `after signing out of iCloud and in again with the same account the rest is moved`(otherBytes: Bool) async throws {
        try await SyncedDevice.with("same-account", oldDatabase: OldAppData.seed) { device in
            let tokens = try ["v1", "v2"].map {
                try NSKeyedArchiver.archivedData(
                    withRootObject: DataAreaSwitchTests.FakeUbiquityToken(accountId: "same-account", archiveSalt: $0), requiringSecureCoding: false,
                )
            }
            device.account.withLock { $0.token = tokens[0] }
            let container = device.account.withLock { $0.container }
            // The migration stops before the older conversation.
            let coordinator = DataAreaMigrationCoordinator.shared
            coordinator.beforeItemHook = { key, _ in if key.id == Self.chats[0] { throw CancellationError() } }
            let first = try await device.launch()
            try #require(first.kind == .iCloud && device.conversationIds(in: first) == [Self.chats[1]])

            let signedOut = try await device.changeAccount(container: nil, token: nil)
            try #require(signedOut.kind == .local)
            #expect(device.conversationIds(in: signedOut).isEmpty)
            #expect(device.titlesInApp.isEmpty)

            coordinator.beforeItemHook = nil
            let again = try await device.changeAccount(container: container, token: tokens[otherBytes ? 1 : 0])
            try #require(again.kind == .iCloud && again.conversationsURL.path == first.conversationsURL.path)
            #expect(device.conversationIds(in: again) == Self.chats)
            // Not the titles: the chat on the screen gets one from its first message.
            #expect(ConversationManager.shared.conversations.value.values.map(\.id).sorted() == Self.chats)
            let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: again))
            #expect(state.conversationsCompleted && state.failedItems.isEmpty)
        }
    }

    // MARK: Migrate Data

    @Test @MainActor
    func `a conversation Migrate Data could not bring back stays listed as failed until Retry brings it back`() async throws {
        try await SyncedDevice.with("retry-lost", puller: NothingInOldCloud(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let chat = Self.chats[0]
            let package = try #require(FDConvStore.existingPackage(conversationId: chat, root: area.conversationsURL))
            try FileManager.default.removeItem(at: package)
            await device.startAgain()
            try #require(device.conversationIds(in: area) == [Self.chats[1]])

            let coordinator = DataAreaMigrationCoordinator.shared
            coordinator.itemFailureHook = { if $0.id == chat { throw CocoaError(.fileWriteOutOfSpace) } }
            // The launch leaves its own behind.
            coordinator.endSession()
            coordinator.openSession()
            try await ConvTest.waitUntil(timeout: .seconds(20)) { coordinator.currentSession?.phase == .finished }
            await device.settle()
            try #require(coordinator.failedItems.value.map(\.id) == [chat])
            coordinator.itemFailureHook = nil

            await #expect(throws: LegacyDataCleanupError.migrationNotFinished) {
                try await DataAreaSwitchCoordinator.shared.runSerializedOperation { try await coordinator.moveOldDataBeforeDeletion() }
            }
            await device.settle()
            #expect(coordinator.failedItems.value.map(\.id) == [chat])

            try await coordinator.retryFailedItems()
            await device.settle()
            #expect(device.conversationIds(in: area) == Self.chats)
            #expect(coordinator.failedItems.value.isEmpty)
        }
    }

    // MARK: Delete Old Data

    /// What is wrong with one conversation when the person deletes the old data.
    enum Trouble: CaseIterable, Sendable {
        case cannotBeMoved
        /// It is still to be moved, into a file another device made.
        case isNotDownloaded
    }

    @Test(arguments: Trouble.allCases) @MainActor
    func `Delete Old Data deletes nothing while a conversation is not whole in this version`(trouble: Trouble) async throws {
        try await SyncedDevice.with("delete-trouble", puller: NothingInOldCloud(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == Self.chats)
            let chat = Self.chats[0]
            let package = try #require(FDConvStore.existingPackage(conversationId: chat, root: area.conversationsURL))
            let away = device.sandbox.folder.appendingPathComponent("away.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: package, to: away)

            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("DeleteTrouble")
            defer { defaults.removePersistentDomain(forName: suite) }
            let folder = device.sandbox.folder
            let database = AppEnvironment.current.legacyDatabase.databaseLocation
            let zoneDeletions = OSAllocatedUnfairLock(initialState: 0)
            let page = SettingController.SettingContent.MaintenanceController()
            page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
                documentsDirectory: { folder },
                fileManager: .default,
                closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: { zoneDeletions.withLock { $0 += 1 } },
                defaults: defaults,
            )
            page.loadViewIfNeeded()

            switch trouble {
            case .cannotBeMoved:
                DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == chat { throw CocoaError(.fileWriteUnknown) } }
            case .isNotDownloaded:
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { $0.completedConversations[chat] = nil }
                try FileManager.default.removeItem(at: package)
                try DataAreaFixtures.placeholder(for: package)
            }
            await #expect(throws: LegacyDataCleanupError.migrationNotFinished) { try await page.performLegacyDataDeletion() }
            await device.settle()
            #expect(FileManager.default.fileExists(atPath: database.path))
            #expect(zoneDeletions.withLock { $0 } == 0)

            // Once it is whole the old data can go.
            DataAreaMigrationCoordinator.shared.itemFailureHook = nil
            if trouble == .isNotDownloaded {
                let day = package.deletingLastPathComponent()
                for item in try FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)
                    where item.lastPathComponent.contains(ConversationPackage.shortId(chat))
                {
                    try FileManager.default.removeItem(at: item)
                }
                try FileManager.default.copyItem(at: away, to: package)
            }
            try await DataAreaMigrationCoordinator.shared.retryFailedItems()
            await device.settle()
            try await page.performLegacyDataDeletion()
            await device.settle()
            #expect(!FileManager.default.fileExists(atPath: database.path))
            #expect(zoneDeletions.withLock { $0 } == 1)
            #expect(device.conversationIds(in: area) == Self.chats)
        }
    }
}
