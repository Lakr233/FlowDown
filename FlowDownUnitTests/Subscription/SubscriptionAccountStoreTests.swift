import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// The accounts of subscriptions in the app: `SubscriptionAccountStore` on a device of its own.
@Suite(.serialized, .globalAppState) @MainActor
struct SubscriptionAccountStoreTests {
    typealias F = DataAreaFixtures
    typealias Accounts = SubscriptionAccounts

    private var store: SubscriptionAccountStore { .shared }

    // MARK: Saving, Editing, Removing

    @Test
    func `a new account is there at once, on the disk, and when the app is started again`() async throws {
        try await SyncedDevice.with("accounts-save") { device in
            let area = try await device.launch()
            #expect(store.hasLoaded && store.accounts.value.isEmpty)
            let second = Accounts.file(creationMs: Accounts.creationMs + 2000), first = Accounts.file(creationMs: Accounts.creationMs + 1000)
            store.save(second)
            store.save(first)
            #expect(store.accounts.value == [first, second], "the oldest first")
            #expect(store.account(id: first.objectId.lowercased()) == first && store.account(id: "another") == nil)
            await store.waitForPendingWrites()
            #expect(Accounts.names(in: area) == [first, second].map { "\($0.objectId).fdmm" }.sorted())

            await device.startAgain {
                #expect(!store.hasLoaded && store.accounts.value.isEmpty, "not read yet")
            }
            #expect(store.hasLoaded && store.accounts.value == [first, second])
        }
    }

    @Test
    func `an edit is written with a later time, and one that changes nothing is not written`() async throws {
        try await SyncedDevice.with("accounts-edit") { device in
            let area = try await device.open()
            let file = Accounts.file()
            let url = Accounts.url(file.objectId, in: area)
            func modificationDate() throws -> Date? { try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date }
            store.save(file)
            await store.waitForPendingWrites()
            let (bytes, date) = try (Data(contentsOf: url), modificationDate())

            store.save(file)
            store.edit(id: file.objectId) {
                $0.models = file.models
                ($0.objectId, $0.creation, $0.modified, $0.modifiedMs) = ("another", .now, .now, 1)
            }
            await store.waitForPendingWrites()
            #expect(try Data(contentsOf: url) == bytes && modificationDate() == date)
            #expect(store.accounts.value == [file])

            store.edit(id: file.objectId.lowercased()) { $0.models[0].isEnabled = false }
            let edited = try #require(store.account(id: file.objectId))
            #expect(!edited.models[0].isEnabled && edited.effectiveModifiedMs > file.effectiveModifiedMs)
            #expect(edited.objectId == file.objectId && edited.creation == file.creation)
            await store.waitForPendingWrites()
            #expect(try ManagedModelFile.decode(from: Data(contentsOf: url)) == edited)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(store.accounts.value == [edited])

            // `save` with an id that is there is an edit, too.
            var signedInAgain = file
            signedInAgain.account.email = "new@example.invalid"
            store.save(signedInAgain)
            let saved = try #require(store.account(id: file.objectId))
            #expect(saved.account == signedInAgain.account && saved.effectiveModifiedMs > edited.effectiveModifiedMs)
            await store.waitForPendingWrites()
        }
    }

    @Test
    func `an account another device dated far ahead can still be changed`() async throws {
        try await SyncedDevice.with("accounts-ahead") { device in
            let area = try await device.open()
            var file = Accounts.file()
            file.modifiedMs = .max
            try await Self.elsewhere { [file] in try SmallFileStore.save(file, in: area) }
            store.edit(id: file.objectId) { $0.models[0].isEnabled = false }
            await store.waitForPendingWrites()
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(store.account(id: file.objectId)?.models[0].isEnabled == false)
        }
    }

    @Test
    func `a removed account is told once and does not come back`() async throws {
        try await SyncedDevice.with("accounts-remove") { device in
            let area = try await device.launch()
            let file = Accounts.file(), key = file.objectId.lowercased()
            let signOuts = SubscriptionSignOuts()
            store.save(file)
            store.remove(id: key)
            #expect(store.accounts.value.isEmpty && store.isRemoved(id: file.objectId))
            await store.waitForPendingWrites()
            #expect(signOuts.ids == [key])
            #expect(Accounts.names(in: area).isEmpty && F.exists(Accounts.markerURL(file.objectId, in: area)))

            // A device that has not heard of it writes the file again, and a sign-in that was under way ends.
            try file.encode().write(to: Accounts.url(file.objectId, in: area))
            await SmallFilesCoordinator.shared.reloadNow()
            store.save(file)
            store.remove(id: file.objectId)
            await store.waitForPendingWrites()
            #expect(store.accounts.value.isEmpty && Accounts.names(in: area).isEmpty && signOuts.ids == [key])

            await device.startAgain()
            #expect(store.accounts.value.isEmpty && store.isRemoved(id: file.objectId))
            #expect(signOuts.ids == [key, key], "each start says it: the sign-in may still be in the Keychain")
        }
    }

    // MARK: Other Devices

    @Test
    func `what another device does shows here without a start`() async throws {
        try await SyncedDevice.with("accounts-elsewhere") { device in
            let area = try await device.open()
            let signOuts = SubscriptionSignOuts()
            let file = Accounts.file()
            @MainActor func expectSoon(_ what: Comment, _ condition: @MainActor () -> Bool) async {
                try? await ConvTest.waitUntil(timeout: .seconds(30), condition)
                #expect(condition(), what)
            }
            try await ConvTest.runOffMain { try SmallFileStore.save(file, in: area) }
            await expectSoon("signed in") { store.accounts.value == [file] }

            let changed = Accounts.file(id: file.objectId, email: "changed@example.invalid", modifiedMs: file.effectiveModifiedMs + 1000)
            try await ConvTest.runOffMain { try SmallFileStore.save(changed, in: area) }
            await expectSoon("changed") { store.accounts.value == [changed] }

            try await ConvTest.runOffMain { try SmallFileStore.delete(id: file.objectId, kind: .managedModel, in: area) }
            await expectSoon("removed") { store.accounts.value.isEmpty && signOuts.ids == [file.objectId.lowercased()] }
            #expect(store.isRemoved(id: file.objectId))
        }
    }

    @Test
    func `an account another device removed while the app was closed is told at the start`() async throws {
        try await SyncedDevice.with("accounts-removed-elsewhere") { device in
            let area = try await device.launch()
            let file = Accounts.file(), key = file.objectId.lowercased()
            store.save(file)
            await store.waitForPendingWrites()
            let signOuts = SubscriptionSignOuts()
            var failure: (any Error)?
            await device.startAgain {
                do { try Data().write(to: Accounts.markerURL(file.objectId, in: area)) } catch { failure = error }
            }
            if let failure { throw failure }
            #expect(signOuts.ids == [key] && store.removedIDs == [key])
            #expect(store.accounts.value.isEmpty && Accounts.names(in: area).isEmpty)
        }
    }

    @Test
    func `an account that is still in iCloud is shown once it is here`() async throws {
        try await SyncedDevice.with("accounts-download") { device in
            let area = try await device.open()
            let file = Accounts.file(), url = Accounts.url(file.objectId, in: area)
            let placeholder = try F.placeholder(for: url)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(store.downloadingFiles == ["\(file.objectId).fdmm"] && store.accounts.value.isEmpty && !store.isRemoved(id: file.objectId))
            try FileManager.default.removeItem(at: placeholder)
            try file.encode().write(to: url)
            #expect(await SmallFilesCoordinator.shared.reloadNewlyDownloadedKinds(in: area) == [.managedModel])
            #expect(store.downloadingFiles.isEmpty && store.accounts.value == [file])
        }
    }

    @Test
    func `accounts only a newer FlowDown knows are not shown and stay as they are`() async throws {
        try await SyncedDevice.with("accounts-newer") { device in
            let area = try await device.open()
            let known = Accounts.file(), other = Accounts.file(provider: "of-a-later-version"), newer = Accounts.file()
            try await ConvTest.runOffMain {
                try SmallFileStore.save(known, in: area)
                try SmallFileStore.save(other, in: area)
                try DataAreaFiles.writeSmallFile(Accounts.ofNewerVersion(newer), to: Accounts.url(newer.objectId, in: area))
            }
            let before = DataAreaSandbox.snapshot(of: area.managedModelsURL)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(store.accounts.value == [known])
            #expect(Set(store.files.map(\.objectId)) == [known.objectId, other.objectId] && store.account(id: other.objectId) == nil)

            store.edit(id: other.objectId) { $0.models = [] }
            store.save(other)
            store.save(newer)
            await store.waitForPendingWrites()
            #expect(store.accounts.value == [known])
            #expect(DataAreaSandbox.snapshot(of: area.managedModelsURL) == before)
        }
    }

    // MARK: Data Areas

    @Test
    func `turning sync off and on keeps the accounts and takes changes and removals along`() async throws {
        try await SyncedDevice.with("accounts-switch") { device in
            let first = try await device.launch()
            try #require(first.kind == .iCloud)
            let signOuts = SubscriptionSignOuts()
            let kept = Accounts.file(), removed = Accounts.file(creationMs: Accounts.creationMs + 1000)
            let other = Accounts.file(provider: "of-a-later-version")
            store.save(kept)
            store.save(removed)
            await store.waitForPendingWrites()
            try await Self.elsewhere { try SmallFileStore.save(other, in: first) }

            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            #expect(store.hasLoaded && store.accounts.value == [kept, removed] && store.files.count == 3)
            store.edit(id: kept.objectId) { $0.models[0].isEnabled = false }
            store.remove(id: removed.objectId)
            await store.waitForPendingWrites()
            let edited = try #require(store.account(id: kept.objectId))

            let iCloud = try await device.setSync(true)
            try #require(iCloud.kind == .iCloud)
            #expect(store.accounts.value == [edited] && store.account(id: kept.objectId)?.models[0].isEnabled == false)
            #expect(Accounts.names(in: iCloud) == [kept, other].map { "\($0.objectId).fdmm" }.sorted())
            #expect(Set(signOuts.ids) == [removed.objectId.lowercased()])
            #expect(signOuts.eraseCount == 0)
        }
    }

    @Test
    func `another iCloud account has other accounts, and nothing counts as removed`() async throws {
        try await SyncedDevice.with("accounts-icloud-account") { device in
            _ = try await device.launch()
            let signOuts = SubscriptionSignOuts()
            let file = Accounts.file()
            store.save(file)
            await store.waitForPendingWrites()
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud)
            #expect(store.hasLoaded && store.accounts.value.isEmpty && !store.isRemoved(id: file.objectId))
            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            #expect(store.accounts.value == [file])
            #expect(signOuts.ids.isEmpty && signOuts.eraseCount == 0)
        }
    }

    @Test
    func `what is changed before the data area is open goes into it`() async throws {
        try await SyncedDevice.with("accounts-opening") { device in
            _ = try await device.launch()
            let old = Accounts.file(), new = Accounts.file(creationMs: Accounts.creationMs + 1000)
            store.save(old)
            await store.waitForPendingWrites()
            let signOuts = SubscriptionSignOuts()
            await device.startAgain {
                store.save(new)
                store.remove(id: old.objectId)
                #expect(store.accounts.value == [new])
            }
            await store.waitForPendingWrites()
            let area = try #require(FDConvDataArea.activeArea)
            #expect(store.accounts.value == [new] && Accounts.names(in: area) == ["\(new.objectId).fdmm"])
            #expect(signOuts.ids == [old.objectId.lowercased()] && F.exists(Accounts.markerURL(old.objectId, in: area)))
        }
    }

    @Test
    func `data of a newer FlowDown is not changed`() async throws {
        try await SyncedDevice.with("accounts-read-only") { device in
            let area = try await device.open()
            let file = Accounts.file()
            store.save(file)
            await store.waitForPendingWrites()
            try Data(#"{"version":99}"#.utf8).write(to: area.formatURL, options: .atomic)
            _ = try await ConvTest.runOffMain { DataAreaFormat.prepare(area, downloadWait: 0) }
            try #require(area.access.isReadOnly)
            let before = DataAreaSandbox.snapshot(of: area.rootURL)
            let signOuts = SubscriptionSignOuts()
            store.save(Accounts.file())
            store.edit(id: file.objectId) { $0.models = [] }
            store.remove(id: file.objectId)
            await store.waitForPendingWrites()
            #expect(store.accounts.value == [file] && !store.isRemoved(id: file.objectId) && signOuts.ids.isEmpty)
            #expect(DataAreaSandbox.snapshot(of: area.rootURL) == before)
        }
    }

    // MARK: Failures and Races

    @Test
    func `after a change that could not be written, what is on the disk is shown`() async throws {
        try await SyncedDevice.with("accounts-failure") { device in
            let area = try await device.open()
            let file = Accounts.file()
            store.save(file)
            await store.waitForPendingWrites()
            let signOuts = SubscriptionSignOuts()
            let folders = [area.managedModelsURL, area.deletedURL]
            func setLocked(_ isLocked: Bool) throws {
                for folder in folders { try FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: folder.path) }
            }
            defer { try? setLocked(false) }
            try setLocked(true)
            store.save(Accounts.file())
            store.edit(id: file.objectId) { $0.models = [] }
            store.remove(id: file.objectId)
            #expect(store.accounts.value.count == 1)
            await store.waitForPendingWrites()
            #expect(store.accounts.value == [file] && !store.isRemoved(id: file.objectId) && signOuts.ids.isEmpty)

            try setLocked(false)
            store.remove(id: file.objectId)
            await store.waitForPendingWrites()
            #expect(store.accounts.value.isEmpty && signOuts.ids == [file.objectId.lowercased()])
        }
    }

    @Test
    func `what is changed after a reload read the files and before it is taken over stays`() async throws {
        try await SyncedDevice.with("accounts-race") { device in
            let area = try await device.open()
            let file = Accounts.file()
            @MainActor func reloadOvertakenBy(_ change: () -> Void) async {
                DataAreaQueue.smallFiles(.managedModel).enqueue {
                    let read = SmallFileStore.loadAll(ManagedModelFile.self, in: area)
                    DispatchQueue.main.async { SubscriptionAccountStore.shared.adoptDataAreaLoad(read, for: area) }
                }
                change()
                holdMainUntilSaved()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
            @MainActor func holdMainUntilSaved() {
                let saved = DispatchSemaphore(value: 0)
                DataAreaQueue.smallFiles(.managedModel).enqueue { saved.signal() }
                #expect(saved.wait(timeout: .now() + 20) == .success)
            }
            await reloadOvertakenBy { store.save(file) }
            #expect(store.accounts.value == [file])
            await reloadOvertakenBy { store.edit(id: file.objectId) { $0.models[0].isEnabled = false } }
            #expect(store.account(id: file.objectId)?.models[0].isEnabled == false)
            await reloadOvertakenBy { store.remove(id: file.objectId) }
            #expect(store.accounts.value.isEmpty)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(store.accounts.value.isEmpty)
        }
    }

    /// Changes the files as another device does, and reads them again.
    private static func elsewhere(_ change: @escaping @Sendable () throws -> Void) async throws {
        try await ConvTest.runOffMain(change)
        await SmallFilesCoordinator.shared.reloadNow()
    }
}
