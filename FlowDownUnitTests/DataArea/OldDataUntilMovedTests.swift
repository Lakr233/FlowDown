@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The 5.x data is moved to the end, whatever comes in between.
@Suite(.serialized, .globalAppState)
struct OldDataUntilMovedTests {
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
            #expect(device.titlesInApp == OldAppData.chatTitles)
            let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: again))
            #expect(state.conversationsCompleted && state.failedItems.isEmpty)
        }
    }
}
