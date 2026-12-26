import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// "Erase All Data", "Reset" and "Reset and Delete iCloud Data" take the accounts of subscriptions, and say that the
/// sign-ins in the Keychain of this device have to go.
@Suite(.serialized, .globalAppState) @MainActor
struct SubscriptionAccountEraseTests {
    typealias F = DataAreaFixtures
    typealias Accounts = SubscriptionAccounts

    private var store: SubscriptionAccountStore { .shared }

    /// A device with one account.
    private static func withAccount(
        _ label: String, isSynced: Bool = true, _ body: (SyncedDevice, any DataArea, ManagedModelFile) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with("accounts-\(label)") { device in
            SyncSettings.setSyncEnabled(isSynced)
            let area = try await device.launch()
            try #require(area.kind == (isSynced ? .iCloud : .local))
            let file = Accounts.file()
            SubscriptionAccountStore.shared.save(file)
            await SubscriptionAccountStore.shared.waitForPendingWrites()
            try #require(Accounts.names(in: area) == ["\(file.objectId).fdmm"])
            try await body(device, area, file)
        }
    }

    // MARK: Erase All Data

    @Test(arguments: [true, false])
    func `Erase All Data takes the accounts, and one can sign in again right after`(isSynced: Bool) async throws {
        try await Self.withAccount("erase-\(isSynced)", isSynced: isSynced) { device, area, file in
            let signOuts = SubscriptionSignOuts()
            try await DataMaintenance.eraseAllData()
            await device.settle()
            #expect(signOuts.eraseCount > 0 && signOuts.ids == [file.objectId.lowercased()])
            #expect(store.accounts.value.isEmpty && Accounts.names(in: area).isEmpty)
            #expect(F.exists(Accounts.markerURL(file.objectId, in: area)) == isSynced, "a marker is for the other devices")

            let count = signOuts.eraseCount
            let new = Accounts.file()
            store.save(new)
            await store.waitForPendingWrites()
            await device.startAgain()
            #expect(store.accounts.value == [new] && signOuts.eraseCount == count)
        }
    }

    /// Someone can sign in again before the next launch goes on with the erase.
    @Test(arguments: [true, false])
    func `closed right after the tap, the next launch takes the accounts of then`(isSignedInSince: Bool) async throws {
        try await Self.withAccount("erase-tap-\(isSignedInSince)") { device, _, file in
            let disk = try await EraseInBackgroundTests.closedAfterTheTap(device)
            let signOuts = SubscriptionSignOuts()
            let since = Accounts.file()
            var failure: (any Error)?
            await device.startAgain {
                disk.putBack()
                guard isSignedInSince else { return }
                let folder = device.sandbox.container.appendingPathComponent("FlowDown/ManagedModels", isDirectory: true)
                do { try since.encode().write(to: folder.appendingPathComponent("\(since.objectId).fdmm")) } catch { failure = error }
            }
            try disk.check()
            if let failure { throw failure }
            #expect(store.accounts.value == (isSignedInSince ? [since] : []))
            #expect(signOuts.ids == [file.objectId.lowercased()])
            #expect((signOuts.eraseCount > 0) == !isSignedInSince, "all sign-ins only when nobody signed in since")
        }
    }

    @Test
    func `closed before the sign-ins were deleted, the next launch deletes them`() async throws {
        try await Self.withAccount("erase-before-keychain", isSynced: false) { device, _, file in
            let support = device.sandbox.directories.applicationSupport
            let copy = device.sandbox.folder.appendingPathComponent("closed", isDirectory: true)
            let erase = SubscriptionAccountStore.eraseCredentials
            SubscriptionAccountStore.eraseCredentials = { try? FileManager.default.copyItem(at: support, to: copy) }
            defer { SubscriptionAccountStore.eraseCredentials = erase }
            try await DataMaintenance.eraseAllData()
            try #require(F.exists(copy))
            let signOuts = SubscriptionSignOuts()
            await device.startAgain {
                try? FileManager.default.removeItem(at: support)
                try? FileManager.default.moveItem(at: copy, to: support)
            }
            #expect(signOuts.eraseCount > 0 && signOuts.ids == [file.objectId.lowercased()])
            #expect(store.accounts.value.isEmpty)
        }
    }

    /// Without iCloud no deletion marker says it.
    @Test
    func `closed right after the accounts were erased, the next launch tells whose sign-ins go`() async throws {
        try await Self.withAccount("erase-after-files", isSynced: false) { device, area, file in
            let support = device.sandbox.directories.applicationSupport
            let copy = device.sandbox.folder.appendingPathComponent("closed", isDirectory: true)
            // Forgetting it is the first thing that happens once the files are gone.
            MCPService.shared.setEnabled(true, for: "some-server")
            let isCopied = OSAllocatedUnfairLock(initialState: false)
            let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).sink { _ in
                guard (try? EraseRecordStore.record(for: area, token: nil))?.toForget != nil else { return }
                isCopied.withLock { isCopied in
                    guard !isCopied, (try? FileManager.default.copyItem(at: support, to: copy)) != nil else { return }
                    isCopied = true
                }
            }
            defer { observer.cancel() }
            try await DataMaintenance.eraseAllData()
            observer.cancel()
            try #require(isCopied.withLock { $0 })
            let signOuts = SubscriptionSignOuts()
            await device.startAgain {
                try? FileManager.default.removeItem(at: support)
                try? FileManager.default.moveItem(at: copy, to: support)
            }
            #expect(signOuts.ids == [file.objectId.lowercased()])
        }
    }

    // MARK: Reset

    @Test
    func `Reset signs this device out, and the account stays in iCloud for the others`() async throws {
        try await Self.withAccount("reset") { device, area, file in
            let signOuts = SubscriptionSignOuts()
            let local = try await device.resetAndStartAgain()
            try #require(local.kind == .local)
            #expect(signOuts.eraseCount > 0)
            #expect(store.accounts.value.isEmpty && Accounts.names(in: local).isEmpty)
            #expect(Accounts.names(in: area) == ["\(file.objectId).fdmm"])
            _ = try await device.setSync(true)
            #expect(store.accounts.value == [file] && !store.isRemoved(id: file.objectId))
        }
    }

    @Test
    func `Reset and Delete iCloud Data takes the account from both`() async throws {
        try await Self.withAccount("reset-icloud") { device, area, file in
            let signOuts = SubscriptionSignOuts()
            try await DataMaintenance.deleteICloudData(willReset: true)
            #expect(signOuts.eraseCount == 1 && signOuts.ids == [file.objectId.lowercased()])
            #expect(!F.exists(area.managedModelsURL))
            _ = try await device.resetAndStartAgain()
            #expect(store.accounts.value.isEmpty)
        }
    }

    @Test
    func `deleting the iCloud data alone signs out of the accounts that were only there`() async throws {
        try await Self.withAccount("delete-icloud") { device, area, both in
            let signOuts = SubscriptionSignOuts()
            let local = try await device.setSync(false)
            try #require(local.kind == .local && Accounts.names(in: area) == Accounts.names(in: local))
            let there = Accounts.file(), root = area.rootURL
            try await ConvTest.runOffMain { try there.encode().write(to: Accounts.url(there.objectId, in: area)) }
            DataMaintenance.iCloudAreaRootProvider = { root }
            try await DataMaintenance.deleteICloudData()
            await device.settle()
            #expect(!F.exists(area.managedModelsURL))
            #expect(store.accounts.value == [both] && !store.isRemoved(id: both.objectId))
            #expect(signOuts.ids == [there.objectId.lowercased()] && signOuts.eraseCount == 0)
        }
    }

    @Test
    func `deleting the iCloud data in use signs out of its accounts`() async throws {
        try await Self.withAccount("delete-icloud-used") { device, _, file in
            let signOuts = SubscriptionSignOuts()
            try await DataMaintenance.deleteICloudData()
            await device.settle()
            #expect(store.accounts.value.isEmpty)
            #expect(signOuts.ids == [file.objectId.lowercased()] && signOuts.eraseCount == 0)
        }
    }
}
