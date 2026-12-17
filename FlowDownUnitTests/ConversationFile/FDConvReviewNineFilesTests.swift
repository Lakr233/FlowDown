import CloudKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 10's fixes of the review of commit 9 (Ato) for the files of deleted conversations: a conversation whose row the
/// database removes for good (a delete or Erase All Data on another device, Erase All Data here, rows purged after 30
/// days or at a sign-out) has its file put on the list of deletions, which the next launch removes (M-1); and the list's
/// edges: a damaged list is moved aside rather than written over, and an entry written before the row was marked never
/// has the file removed, while a delete may be marking it or after a sign-out took the row (L-b).
@Suite(.serialized, .globalAppState)
struct FDConvReviewNineFilesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias R8 = FDConvReviewEightTests
    typealias Script = FDConvSessionTests.Script

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A root of the test's own, where the launch clean-up looks (`FDConvSession.packageRoot`).
    @MainActor
    static func withRoot(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-review-nine-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalRoot = FDConvSession.packageRoot
        FDConvSession.packageRoot = { root }
        defer { FDConvSession.packageRoot = originalRoot }
        try await body(root)
    }

    /// Makes the file of conversation `id` under `root`, named after its creation time as `storage` gives it back.
    static func package(of id: String, in storage: Storage, root: URL) throws -> URL {
        let creation = try #require(storage.conversationWith(identifier: id)?.creation)
        return try FDConvStore.open(conversationId: id, creation: creation, root: root).packageURL
    }

    static func entry(_ id: String, _ package: URL, root: URL, marked: Bool) throws -> FDConvStore.PendingDeletion {
        FDConvStore.PendingDeletion(conversationId: id, package: try #require(FDConvStore.relativePath(ofPackage: package, root: root)), marked: marked)
    }

    // MARK: M-1: Rows Removed For Good

    /// Ato's M-1: a delete from iCloud removes the row here (`handleRemoteDeleted`), it is not marked deleted, and nothing
    /// listed the file, so the launch kept it for good (a file without a row stays: a sign-out empties the tables). Now
    /// the file goes on the list, as deleted, once the row is gone, and the next launch removes it; the files of the
    /// other conversations, and one without a row, stay.
    @Test @MainActor
    func `a conversation deleted on another device loses its file at the next launch`() async throws {
        try await Self.withRoot { root in
            try await SyncTestEnv.with { here in
                here.storage.conversationFilesRoot = { root }
                let made = (0 ..< 3).map { index in here.storage.conversationMake { $0.update(\.title, to: "Synced \(index)") } }
                let packages = try made.prefix(2).map { try Self.package(of: $0.id, in: here.storage, root: root) }
                let noRow = try FDConvStore.open(conversationId: UUID().uuidString, creation: Date(), root: root).packageURL
                let list = FDConvStore.pendingDeletionsURL(root: root)

                await here.fetch(deletions: [made[0], made[2]].map { SyncTestEnv.recordID(objectId: $0.id, tableName: Conversation.tableName) })
                let rows = try here.storage.conversationIdentifiersByRemoval()
                #expect(rows.active == [made[1].id] && rows.removed.isEmpty, "the rows go")
                #expect(FDConvStore.pendingDeletions(in: list) == [try Self.entry(made[0].id, packages[0], root: root, marked: true)], "the one with a file is listed")

                let removed = FDConvSession.removeDeletedPackages(storage: here.storage)
                #expect(removed.map(\.lastPathComponent) == [packages[0].lastPathComponent], "\(removed)")
                #expect(!Self.exists(packages[0]) && Self.exists(packages[1]) && Self.exists(noRow) && !Self.exists(list))
                #expect(FDConvSession.removeDeletedPackages(storage: here.storage).isEmpty)
            }
        }
    }

    /// Erase All Data on another device: every row it had goes here as a delete from iCloud (as
    /// `StorageEraseAllDataTests` checks), and every file of those conversations is listed and removed at the next
    /// launch; a file without a row stays.
    @Test @MainActor
    func `erase all data on another device removes the files here at the next launch`() async throws {
        try await Self.withRoot { root in
            try await SyncTestEnv.with { device in
                try await SyncTestEnv.with { here in
                    here.storage.conversationFilesRoot = { root }
                    let made = (0 ..< 2).map { index in device.storage.conversationMake { $0.update(\.title, to: "Erased \(index)") } }
                    try here.storage.handleRemoteUpsert(modifications: made.map { try SyncTestEnv.serverRecord(for: $0, tableName: Conversation.tableName) })
                    let packages = try made.map { try Self.package(of: $0.id, in: here.storage, root: root) }
                    let noRow = try FDConvStore.open(conversationId: UUID().uuidString, creation: Date(), root: root).packageURL

                    try device.storage.eraseAllData()
                    let batch = try #require(await device.nextBatchForQueue(device.storage.pendingUploadList(tables: SyncEngine.syncedTables)))
                    await here.fetch(deletions: batch.recordIDsToDelete)
                    let rows = try here.storage.conversationIdentifiersByRemoval()
                    #expect(rows.active.isEmpty && rows.removed.isEmpty)
                    let list = FDConvStore.pendingDeletionsURL(root: root)
                    #expect(Set(FDConvStore.pendingDeletions(in: list)) == Set(try zip(made, packages).map { try Self.entry($0.id, $1, root: root, marked: true) }))

                    let removed = FDConvSession.removeDeletedPackages(storage: here.storage)
                    #expect(Set(removed.map(\.lastPathComponent)) == Set(packages.map(\.lastPathComponent)), "\(removed)")
                    #expect(Self.exists(noRow) && !Self.exists(list))
                }
            }
        }
    }

    /// Erase All Data here marks every row deleted, and lists every file: once the rows are gone (here a sign-out right
    /// after, before the next launch), the next launch still removes them; a file without a row stays. A database without
    /// a root (here, one of its own) lists nothing.
    @Test @MainActor
    func `erase all data here lists every file, which goes at the next launch even once the rows are gone`() async throws {
        try await R8.withRootAndStorage { root, storage in
            storage.conversationFilesRoot = { root }
            let made = (0 ..< 3).map { index in storage.conversationMake { $0.update(\.title, to: "Here \(index)") } }
            let packages = try made.prefix(2).map { try Self.package(of: $0.id, in: storage, root: root) }
            let noRow = try FDConvStore.open(conversationId: UUID().uuidString, creation: Date(), root: root).packageURL
            let list = FDConvStore.pendingDeletionsURL(root: root)

            try storage.eraseAllData()
            #expect(Set(FDConvStore.pendingDeletions(in: list)) == Set(try zip(made, packages).map { try Self.entry($0.id, $1, root: root, marked: true) }))
            try storage.clearLocalData(tables: SyncEngine.syncedTables)
            let removed = FDConvSession.removeDeletedPackages(storage: storage)
            #expect(Set(removed.map(\.lastPathComponent)) == Set(packages.map(\.lastPathComponent)), "\(removed)")
            #expect(Self.exists(noRow) && !Self.exists(list))

            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-no-root-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let other = try R8.emptyStorage(in: directory)
            let kept = other.conversationMake { $0.update(\.title, to: "No root") }
            let keptPackage = try Self.package(of: kept.id, in: other, root: root)
            try other.eraseAllData()
            #expect(!Self.exists(list) && Self.exists(keptPackage), "a database without a root lists nothing")
        }
    }

    /// Rows deleted with the switch off (marked deleted, their files kept) are purged after 30 days
    /// (`clearDeletedRecords`) or at a sign-out: their files go on the list first, and the next launch removes them. A
    /// row deleted lately stays marked (its file goes at the next launch as before), and a sign-out keeps the file of a
    /// conversation that is not deleted (review of commit 8, H2).
    @Test @MainActor
    func `rows of deleted conversations purged after 30 days or at a sign-out leave their files listed`() async throws {
        try await R8.withRootAndStorage { root, storage in
            storage.conversationFilesRoot = { root }
            // Deleted 31 days ago, its row written as it is (created on a whole second, so that its file is named the same
            // from the row as from here).
            let day: TimeInterval = 24 * 60 * 60
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let old = FDSeedRowFactory().conversation(title: "Deleted long ago", creation: now.addingTimeInterval(-40 * day), removedAt: now.addingTimeInterval(-31 * day))
            try FDSeedRowFactory.insert(into: storage, conversations: [old])
            let recent = storage.conversationMake { $0.update(\.title, to: "Deleted lately") }
            let active = storage.conversationMake { $0.update(\.title, to: "Not deleted") }
            let oldPackage = try FDConvStore.open(conversationId: old.id, creation: old.creation, root: root).packageURL
            let recentPackage = try Self.package(of: recent.id, in: storage, root: root)
            let activePackage = try Self.package(of: active.id, in: storage, root: root)
            let list = FDConvStore.pendingDeletionsURL(root: root)
            storage.conversationRemove(conversationWith: recent.id)

            await storage.clearDeletedRecords().value
            var rows = try storage.conversationIdentifiersByRemoval()
            #expect(rows.active == [active.id] && rows.removed == [recent.id], "the row deleted long ago is purged")
            #expect(FDConvStore.pendingDeletions(in: list) == [try Self.entry(old.id, oldPackage, root: root, marked: true)])

            try storage.clearLocalData(tables: SyncEngine.syncedTables)
            rows = try storage.conversationIdentifiersByRemoval()
            #expect(rows.active.isEmpty && rows.removed.isEmpty)
            #expect(Set(FDConvStore.pendingDeletions(in: list)) == [try Self.entry(old.id, oldPackage, root: root, marked: true), try Self.entry(recent.id, recentPackage, root: root, marked: true)])

            let removed = FDConvSession.removeDeletedPackages(storage: storage)
            #expect(Set(removed.map(\.lastPathComponent)) == [oldPackage.lastPathComponent, recentPackage.lastPathComponent], "\(removed)")
            #expect(Self.exists(activePackage) && !Self.exists(list), "the file of the conversation not deleted stays")
            #expect(FDConvStore.conversationId(ofPackage: activePackage) == active.id.lowercased())
        }
    }

    // MARK: L-b: The List Of Deletions

    /// Ato's L-b: a list that could not be decoded read as empty, and the next change wrote over it, its entries gone.
    /// Now it is moved aside (`pending-deletions.json.corrupt-<ms>-<random>` beside it, in the local state folder since
    /// step 3; its bytes kept) and the list starts again;
    /// one that cannot be read now is not written over: the change throws, and a read finds nothing without moving it.
    /// Unreadable here as a folder in its place, which no one can read, root included (review of commit 10, L-3: a file
    /// without permission is read by root, and the check was skipped). A list written before is read as it was (no
    /// `marked`: written before the mark), and `marked` is in the file only when true.
    @Test
    func `a damaged list of deletions is moved aside, never written over`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-list-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let local = FDConvStore.localStateFolder(forRoot: root)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: local)
        }
        let list = FDConvStore.pendingDeletionsURL(root: root)
        func aside() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("pending-deletions.json.corrupt-") }
        }
        let damaged = Data("[{\"conversationId\":\"a\",\"package\":\"2026-01/2026-01-01/00-00-00-a.fdconv\"".utf8)
        try damaged.write(to: list)
        let added = FDConvStore.PendingDeletion(conversationId: "B", package: "2026-01/2026-01-01/00-00-00-b.fdconv")
        try FDConvStore.addPendingDeletion(added, in: list)
        #expect(FDConvStore.pendingDeletions(in: list) == [added])
        let moved = try aside()
        #expect(moved.count == 1 && (try? Data(contentsOf: moved[0])) == damaged, "the damaged list is kept, as it was")

        try Data("not a list".utf8).write(to: list)
        #expect(FDConvStore.pendingDeletions(in: list).isEmpty)
        #expect(try aside().count == 2 && !Self.exists(list))

        try FileManager.default.createDirectory(at: list, withIntermediateDirectories: true)
        let inside = list.appendingPathComponent("inside")
        try Data("kept".utf8).write(to: inside)
        #expect(throws: (any Error).self) { try FDConvStore.addPendingDeletion(.init(conversationId: "c", package: "p.fdconv"), in: list) }
        #expect(throws: (any Error).self) { try FDConvStore.removePendingDeletion(conversationId: "B", in: list) }
        #expect(FDConvStore.pendingDeletions(in: list).isEmpty)
        #expect(try aside().count == 2, "a list that cannot be read now is not moved aside")
        #expect((try? Data(contentsOf: inside)) == Data("kept".utf8), "nor written over")
        try FileManager.default.removeItem(at: list)
        try JSONEncoder().encode([added]).write(to: list)
        #expect(FDConvStore.pendingDeletions(in: list) == [added], "read again once it can be")

        let earlier = Data("[{\"conversationId\":\"d\",\"package\":\"2026-01/2026-01-01/00-00-00-d.fdconv\"}]".utf8)
        let read = try JSONDecoder().decode([FDConvStore.PendingDeletion].self, from: earlier)
        #expect(read == [.init(conversationId: "d", package: "2026-01/2026-01-01/00-00-00-d.fdconv", marked: false)])
        #expect(String(decoding: try JSONEncoder().encode(read[0]), as: UTF8.self).contains("marked") == false)
        var marked = read[0]
        marked.marked = true
        #expect(String(decoding: try JSONEncoder().encode(marked), as: UTF8.self).contains("\"marked\":true"))
    }

    /// Ato's L-b: the launch clean-up runs on a queue, and dropped an entry whose row was not marked deleted yet as \"not
    /// deleted\", while a delete could be about to mark it. Now an entry written before the mark stays with its file while
    /// the row is active (the delete then goes through, and the next launch removes the file), and also once a sign-out
    /// took the row: nothing says that conversation was deleted. An entry noted marked whose conversation is active again
    /// (restored, made again with its id) comes off the list, the file kept, before and after a sign-out.
    @Test @MainActor
    func `an entry written before the mark never has an active conversation's file removed`() async throws {
        try await R8.withRootAndStorage { root, storage in
            storage.conversationFilesRoot = { root }
            let list = FDConvStore.pendingDeletionsURL(root: root)
            let deleting = storage.conversationMake { $0.update(\.title, to: "Being deleted") }
            let stopped = storage.conversationMake { $0.update(\.title, to: "Delete stopped before the mark") }
            let back = storage.conversationMake { $0.update(\.title, to: "Back since its delete") }
            let packages = try [deleting, stopped, back].map { try Self.package(of: $0.id, in: storage, root: root) }
            let entries = try [
                Self.entry(deleting.id, packages[0], root: root, marked: false),
                Self.entry(stopped.id, packages[1], root: root, marked: false),
                Self.entry(back.id, packages[2], root: root, marked: true),
            ]
            try FDConvStore.addPendingDeletions(entries, in: list)

            #expect(FDConvSession.removeDeletedPackages(storage: storage).isEmpty)
            #expect(packages.allSatisfy(Self.exists))
            #expect(FDConvStore.pendingDeletions(in: list) == Array(entries.prefix(2)), "the entries written before the mark stay")

            storage.conversationRemove(conversationWith: deleting.id)
            #expect(FDConvSession.removeDeletedPackages(storage: storage).map(\.lastPathComponent) == [packages[0].lastPathComponent])
            #expect(FDConvStore.pendingDeletions(in: list) == [entries[1]])

            try storage.clearLocalData(tables: SyncEngine.syncedTables)
            #expect(FDConvSession.removeDeletedPackages(storage: storage).isEmpty)
            #expect(Self.exists(packages[1]) && Self.exists(packages[2]), "a sign-out took the rows, the files stay")
            #expect(FDConvStore.pendingDeletions(in: list) == [entries[1]])
        }
    }

    /// Ato's L-b: when the mark failed, the entry came off with `try?`; had that failed too, a sign-out later would have
    /// had the next launch remove the file of a conversation never deleted. Now such an entry (written before the mark)
    /// never has the file removed: here the list cannot be written as the mark fails, so the entry stays; the launch
    /// keeps the file with no row at all (after a sign-out) and with the row active, and the conversation goes on.
    /// Deleted after all, its file goes.
    @Test @MainActor
    func `a delete whose mark fails and whose entry cannot come off keeps the file for good`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let package = h.store.packageURL
            let root = try FDConvSession.packageRoot()
            let list = FDConvSession.pendingDeletionsURL(root: root)
            // The list lives in the local state folder since step 3, not in the root: that folder is the one locked.
            let listFolder = list.deletingLastPathComponent()
            let manager = FileManager.default
            let mark = FDConvSession.markConversationRemoved
            defer {
                FDConvSession.markConversationRemoved = mark
                try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: listFolder.path)
            }
            FDConvSession.markConversationRemoved = { _ in
                // The list cannot be changed any more either, so its entry cannot come off.
                try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: listFolder.path)
                throw CocoaError(.fileWriteUnknown)
            }
            ConversationManager.shared.deleteConversation(identifier: id)
            FDConvSession.markConversationRemoved = mark
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: listFolder.path)
            #expect(FDConvStore.pendingDeletions(in: list) == [try Self.entry(id, package, root: root, marked: false)], "the entry stays, written before the mark")
            #expect(try Self.exists(package) && sdb.conversationActiveIdentifiers().contains(id))

            // A sign-out before the next launch: the database it reads has no row of the conversation.
            let directory = manager.temporaryDirectory.appendingPathComponent("fdconv-signed-out-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: directory) }
            let signedOut = try R8.emptyStorage(in: directory)
            #expect(FDConvSession.removeDeletedPackages(storage: signedOut).isEmpty && Self.exists(package), "no row: the file stays")
            #expect(FDConvSession.removeDeletedPackages().isEmpty && Self.exists(package), "the row active: the file stays")
            #expect(FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [id.lowercased()])
            try await h.sendAndWait("Still here?")
            #expect(h.rows == ["user Hello.", "assistant Done.", "user Still here?", "assistant Done."], "\(h.rows)")

            ConversationManager.shared.deleteConversation(identifier: id)
            #expect(!Self.exists(package) && !Self.exists(list))
        }
    }
}
