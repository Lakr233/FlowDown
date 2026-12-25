import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing

/// "Erase All Data" and what else happens to conversations at the same time: iCloud Sync is switched, a conversation file is
/// opened or exported, a change or a clean-up waits for its turn.
@Suite(.serialized, .globalAppState)
struct EraseAndOtherChangesTests {
    typealias F = DataAreaFixtures
    typealias E = EraseInBackgroundTests

    // MARK: iCloud Sync Is Switched

    @Test(arguments: [true, false]) @MainActor
    func `everything goes that was made, changed and deleted during a switch when the erase was asked for meanwhile`(turnsOn: Bool) async throws {
        try await E.withChats(5, "after-switch", isSynced: !turnsOn) { device, _, old in
            let manager = ConversationManager.shared
            let record = ICloudMoveStore.fileURL(in: device.sandbox.directories.local)
            let hold = turnsOn ? E.Hold { $0.path.contains("/Models/") && F.exists(record) } : E.Hold { $0.path.contains("/LocalData/Models/") }
            defer { hold.end() }
            let switching = Task { try await device.setSync(turnsOn) }
            try await hold.reached()
            let ids = old.packages.keys.sorted()
            manager.editConversation(identifier: ids[0]) { $0.update(\.title, to: "Changed meanwhile") }
            manager.deleteConversation(identifier: ids[1])
            let made = manager.createNewConversation { $0.update(\.title, to: "Made meanwhile") }
            #expect(DataEraser.shared.start())
            try await ConvTest.waitUntil { DataAreaSwitchCoordinator.shared.hasWaiting }
            hold.end()
            let next = try await switching.value
            try #require(next.kind == (turnsOn ? .iCloud : .local))
            try await ConvTest.waitUntil(timeout: .seconds(60)) { DataEraser.shared.latest?.isRunning == false }
            await device.settle()

            #expect(DataEraser.shared.latest?.step == .finished)
            let root = next.conversationsURL
            #expect(device.titlesInApp.isEmpty && device.conversationIds(in: next).isEmpty)
            #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: root)).isEmpty)
            #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)).isEmpty)
            // The app starts with a chat of its own when there is none.
            let own = try #require(await device.startAgain())
            #expect(!ids.contains(own) && own != made.id)
            #expect(Self.idsInApp == [own] && device.conversationIds(in: next) == [own])
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `what is made during an erase is in the data area that is switched to after it, and nothing else`(turnsOn: Bool) async throws {
        try await E.withChats(8, "before-switch", isSynced: !turnsOn) { device, area, old in
            let hold = E.Hold(at: old, after: 3)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let made = try await E.Made(on: device, in: area)
            let switching = Task { try await device.setSync(turnsOn) }
            try await ConvTest.waitUntil { DataAreaSwitchCoordinator.shared.hasWaiting }
            #expect(FDConvDataArea.activeArea === area)
            hold.end()
            try await erase.value
            let next = try await switching.value
            try #require(next.kind == (turnsOn ? .iCloud : .local))
            #expect(old.left(in: next).isEmpty)
            await made.expectIsThere(on: device, in: next, isMoved: true)
            await device.startAgain()
            await made.expectIsThere(on: device, in: next, isMoved: true)
        }
    }

    // MARK: Conversation Files

    @Test(arguments: [true, false], [false, true]) @MainActor
    func `a conversation file opened during an erase, or when it goes on at launch, is in the list`(isSynced: Bool, isClosed: Bool) async throws {
        try await E.withChats(6, "opened-\(isClosed)", isSynced: isSynced) { device, area, old in
            let manager = ConversationManager.shared
            let (id, package) = try Self.oneThatGoesLate(old)
            let file = device.sandbox.folder.appendingPathComponent("Shared.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: package, to: file)
            let hold = E.Hold(at: old, after: 1)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            await #expect(throws: NSError.self) { try await manager.exportConversationFile(identifier: id) }
            var opening: Task<Conversation.ID, any Error>?
            // The app starts with a chat of its own when there is none.
            var own: Conversation.ID?
            if isClosed {
                let disk = try E.Disk(of: device)
                hold.end()
                try await erase.value
                own = await device.startAgain {
                    disk.putBack()
                    opening = Task { @MainActor in try await manager.importConversationFile(at: file) }
                }
                try disk.check()
            } else {
                opening = Task { @MainActor in try await manager.importConversationFile(at: file) }
                try await ConvTest.waitUntil { DataAreaSwitchCoordinator.shared.hasWaiting }
                #expect(F.exists(package))
                hold.end()
                try await erase.value
            }
            let opened = try await #require(opening).value
            await device.settle()
            // The deletion marker is for the old one, on every device.
            #expect((opened == id) == !isSynced)
            let area = try #require(isClosed ? FDConvDataArea.activeArea : area)
            if let own { #expect(own != opened && old.packages[own] == nil) }
            let expected = [opened, own].compactMap(\.self).sorted()
            #expect(Self.idsInApp == expected && device.conversationIds(in: area) == expected)
            await device.startAgain()
            #expect(Self.idsInApp == expected)
        }
    }

    /// An export opens the conversation once its file is downloaded, which takes a while.
    @Test @MainActor
    func `a conversation whose export gets to it after everything is erased does not come back`() async throws {
        try await E.withChats(4, "exported", isSynced: true) { device, area, old in
            let (id, _) = try Self.oneThatGoesLate(old)
            try await DataMaintenance.eraseAllData()
            await ConversationSessionManager.shared.session(for: id).waitUntilOpen()
            await #expect(throws: NSError.self) { try await ConversationManager.shared.exportConversationFile(identifier: id) }
            await device.settle()
            #expect(device.titlesInApp.isEmpty && device.conversationIds(in: area).isEmpty)
        }
    }

    // MARK: What Waits For Its Turn

    /// `flushIfDownloaded` is what the device does that made the change while it was offline.
    @Test @MainActor
    func `a change from before the erase that gets into the file late does not keep a conversation, one made since does`() async throws {
        try await E.withChats(6, "late-change", isSynced: true) { device, area, old in
            let root = area.conversationsURL
            let own = old.packages.filter { !OldAppData.chatIds.contains($0.key) }.sorted { $0.value.path < $1.value.path }
            let (before, since) = (own[own.count - 2], own[own.count - 1])
            let changedBefore = ConversationTimestamp.milliseconds(of: Date())
            let hold = E.Hold(at: old, after: 1)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            for (chat, time) in [(before, changedBefore), (since, ConversationTimestamp.milliseconds(of: Date()))] {
                let path = try #require(FDConvStore.relativePath(ofPackage: chat.value, root: root))
                let edit = PendingConversationEdit(
                    conversationId: chat.key, packagePath: path, creationMs: F.creationMs, info: ConversationInfo(title: "Changed"), updatedAtMs: time,
                )
                try PendingConversationEdits.record(edit, in: PendingConversationEdits.fileURL(root: root))
                let isWritten = try await Task.detached { try PendingConversationEdits.flushIfDownloaded(conversationId: chat.key, packagePath: path, root: root) }.value
                try #require(isWritten)
            }
            hold.end()
            try await erase.value
            await device.settle()
            #expect(device.conversationIds(in: area) == [since.key])
            #expect(device.titlesInApp == ["Changed"])
        }
    }

    @Test @MainActor
    func `a clean-up of deleted pictures that waits behind the erase of its conversation leaves nothing`() async throws {
        try await E.withChats(4, "pictures", isSynced: true) { device, area, old in
            let root = area.conversationsURL
            let (id, package) = try Self.oneThatGoesLate(old)
            let place = package.standardizedFileURL.path
            let hold = E.Hold { $0.standardizedFileURL.path == place && DataEraser.shared.latest?.step == .conversations }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            try LocalStateFiles.encoded([AttachmentCleanup.Waiting(package: path, conversationId: id, due: 1)]).write(to: AttachmentCleanup.fileURL(root: root))
            AttachmentCleanup.lookAtDue(in: area)
            hold.end()
            try await erase.value
            await device.settle()
            #expect(!F.exists(package) && device.conversationIds(in: area).isEmpty)
            #expect(AttachmentCleanup.waiting(root: root).isEmpty)
        }
    }

    // MARK: Databases That Were Set Aside

    @Test @MainActor
    func `databases that were set aside go when the erase goes on at the next launch, and a newer one stays`() async throws {
        try await E.withChats(5, "set-aside", isSynced: true) { device, _, old in
            let names = { SetAsideDatabase.all(in: device.sandbox.folder).map(\.directory.lastPathComponent) }
            _ = try SetAsideDatabaseAppTests.setAside(on: device)
            let hold = E.Hold(at: old, after: 2)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            #expect(names().count == 1, "they go last")
            let disk = try E.Disk(of: device)
            hold.end()
            try await erase.value
            #expect(names().isEmpty)

            let newer = try SetAsideDatabaseAppTests.setAside(on: device, name: "Objects+Recovery+1800000000").directory
            _ = try SetAsideDatabaseAppTests.setAside(on: device)
            try #require(names().count == 2)
            await device.startAgain { disk.putBack() }
            try disk.check()
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(names() == [newer.lastPathComponent])
        }
    }

    @Test @MainActor
    func `a database that was set aside and cannot be deleted goes with Try Again, and what is new stays`() async throws {
        try await E.withChats(4, "set-aside-locked", isSynced: true) { device, area, old in
            let folder = try SetAsideDatabaseAppTests.setAside(on: device).directory
            func setLocked(_ isLocked: Bool) { try? FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: folder.path) }
            defer { setLocked(false) }
            setLocked(true)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            await device.settle()
            let progress = try #require(DataEraser.shared.latest)
            #expect(progress.step == .failed(left: 0))
            #expect(DeletionViewState.make(progress).rows.map(\.status) == [.warning(count: 0), .completed])
            #expect(old.left(in: area).isEmpty && F.exists(folder))

            let made = try await E.Made(on: device, in: area)
            setLocked(false)
            try await DataEraser.shared.retry()
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(!F.exists(folder))
            await made.expectIsThere(on: device, in: area)
        }
    }

    // MARK: Helpers

    @MainActor
    private static var idsInApp: [Conversation.ID] { ConversationManager.shared.conversations.value.keys.sorted() }

    /// Not one of the old database, and not among the first to go.
    private static func oneThatGoesLate(_ old: E.Old) throws -> (id: String, package: URL) {
        let own = old.packages.filter { !OldAppData.chatIds.contains($0.key) }
        let last = try #require(own.max { $0.value.path < $1.value.path })
        return (last.key, last.value)
    }
}
