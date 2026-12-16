import CloudKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 11's fixes of the review of commit 10 (Ato) for the files of deleted conversations and the package root: a
/// delete from iCloud lists the files in the transaction that removes the rows, before they go, and keeps the rows marked
/// deleted when the list cannot be written (L-2); the 30-day purge keeps the rows when it cannot list their files, and a
/// list that cannot be read is never written over (L-3, with the damaged-list test in `FDConvReviewNineFilesTests`); a
/// file named from another time than its row's is still listed; the package root is read and set from many threads.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTenFilesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias R8 = FDConvReviewEightTests
    typealias R9F = FDConvReviewNineFilesTests

    /// Values noted from any thread.
    final class Notes<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Value] = []
        func add(_ value: Value) { lock.withLock { values.append(value) } }
        var all: [Value] { lock.withLock { values } }
    }

    /// Puts a folder where the list of deletions under `root` goes: no one can read or write the list, root included.
    static func blockList(in root: URL) throws -> URL {
        let list = FDConvStore.pendingDeletionsURL(root: root)
        try FileManager.default.createDirectory(at: list, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: list.appendingPathComponent("inside"))
        return list
    }

    static func deletion(of conversation: Conversation) -> CKRecord.ID {
        SyncTestEnv.recordID(objectId: conversation.id, tableName: Conversation.tableName)
    }

    // MARK: L-2: Deletes From iCloud

    /// Ato's L-2: a delete from iCloud listed the files once the transaction that removed the rows was through; an app
    /// stopped in between lost the rows and kept the files for good. Now they are listed in that transaction, before the
    /// rows go: when the list is written, the row is still there. The next launch removes the file.
    @Test @MainActor
    func `a delete from iCloud lists the file before the row goes`() async throws {
        try await R9F.withRoot { root in
            try await SyncTestEnv.with { here in
                let made = here.storage.conversationMake { $0.update(\.title, to: "Deleted elsewhere") }
                let package = try R9F.package(of: made.id, in: here.storage, root: root)
                let storage = here.storage
                let id = made.id
                let rowWhenListed = Notes<Bool>()
                here.storage.conversationFilesRoot = {
                    rowWhenListed.add(storage.conversationWith(identifier: id) != nil)
                    return root
                }

                await here.fetch(deletions: [Self.deletion(of: made)])
                #expect(rowWhenListed.all == [true], "the file is listed while the row is there: \(rowWhenListed.all)")
                let rows = try here.storage.conversationIdentifiersByRemoval()
                #expect(rows.active.isEmpty && rows.removed.isEmpty, "the row goes")
                let list = FDConvStore.pendingDeletionsURL(root: root)
                #expect(FDConvStore.pendingDeletions(in: list) == [try R9F.entry(made.id, package, root: root, marked: true)])
                #expect(FDConvSession.removeDeletedPackages(storage: here.storage).map(\.lastPathComponent) == [package.lastPathComponent])
                #expect(!R9F.exists(package) && !R9F.exists(list))
            }
        }
    }

    /// L-2, when the list cannot be written (here a folder in its place): the row of the conversation with a file is kept,
    /// marked deleted, rather than removed with its file left for good, and no longer shows; a conversation without a file
    /// loses its row as before. Nothing is rolled back: iCloud does not send the deletions again. The next launch, the
    /// list fixed, removes the file of the conversation marked deleted.
    @Test @MainActor
    func `a delete from iCloud whose file cannot be listed keeps the row marked deleted until the file goes`() async throws {
        try await R9F.withRoot { root in
            try await SyncTestEnv.with { here in
                here.storage.conversationFilesRoot = { root }
                let made = (0 ..< 3).map { index in here.storage.conversationMake { $0.update(\.title, to: "Deleted elsewhere \(index)") } }
                let package = try R9F.package(of: made[0].id, in: here.storage, root: root)
                let list = try Self.blockList(in: root)

                await here.fetch(deletions: [Self.deletion(of: made[0]), Self.deletion(of: made[1])])
                let rows = try here.storage.conversationIdentifiersByRemoval()
                #expect(rows.active == [made[2].id] && rows.removed == [made[0].id], "\(rows)")
                #expect(here.storage.conversationList().map(\.id) == [made[2].id])
                #expect(R9F.exists(package))

                try FileManager.default.removeItem(at: list)
                #expect(FDConvSession.removeDeletedPackages(storage: here.storage).map(\.lastPathComponent) == [package.lastPathComponent])
                #expect(!R9F.exists(package))
            }
        }
    }

    // MARK: L-3: The 30-Day Purge When The List Cannot Be Written

    /// Ato's L-3: the 30-day purge keeps the rows of conversations whose files it cannot list (here the list is a folder,
    /// which no one can read or write, root included), marked deleted as they were, and purges them, their files listed,
    /// once it can.
    @Test @MainActor
    func `the 30-day purge keeps the rows of conversations whose files cannot be listed`() async throws {
        try await R8.withRootAndStorage { root, storage in
            storage.conversationFilesRoot = { root }
            let day: TimeInterval = 24 * 60 * 60
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let old = FDSeedRowFactory().conversation(title: "Deleted long ago", creation: now.addingTimeInterval(-40 * day), removedAt: now.addingTimeInterval(-31 * day))
            try FDSeedRowFactory.insert(into: storage, conversations: [old])
            let package = try FDConvStore.open(conversationId: old.id, creation: old.creation, root: root).packageURL
            let list = try Self.blockList(in: root)

            await storage.clearDeletedRecords().value
            var rows = try storage.conversationIdentifiersByRemoval()
            #expect(rows.active.isEmpty && rows.removed == [old.id], "the row stays, marked deleted: \(rows)")

            try FileManager.default.removeItem(at: list)
            await storage.clearDeletedRecords().value
            rows = try storage.conversationIdentifiersByRemoval()
            #expect(rows.active.isEmpty && rows.removed.isEmpty, "\(rows)")
            #expect(FDConvStore.pendingDeletions(in: list) == [try R9F.entry(old.id, package, root: root, marked: true)])
        }
    }

    // MARK: Files Named From Another Time

    /// Review of commit 10, not verified then: the files of deleted conversations were looked for under the name their
    /// row's creation time gives, so a file named from another time (a session opened for a conversation whose row could
    /// not be read names it from the time it opened) was missed and kept for good. Now, with none under that name, the
    /// package whose header names the conversation is listed; another conversation's with the same end of name is not.
    @Test @MainActor
    func `a file named from another time than its row's is still listed when the row goes`() async throws {
        try await R9F.withRoot { root in
            try await SyncTestEnv.with { here in
                here.storage.conversationFilesRoot = { root }
                let made = here.storage.conversationMake { $0.update(\.title, to: "Named otherwise") }
                let creation = try #require(here.storage.conversationWith(identifier: made.id)?.creation)
                let package = try FDConvStore.open(conversationId: made.id, creation: creation.addingTimeInterval(7), root: root).packageURL
                #expect(!FDConvStore.hasPackage(conversationId: made.id, creation: creation, root: root))
                let twinId = String(made.id.prefix(8)) + "-0000-4000-8000-000000000001"
                let twin = try FDConvStore.open(conversationId: twinId, creation: creation.addingTimeInterval(9), root: root).packageURL
                #expect(twin.lastPathComponent.hasSuffix(String(package.lastPathComponent.suffix(16))))

                await here.fetch(deletions: [Self.deletion(of: made)])
                let list = FDConvStore.pendingDeletionsURL(root: root)
                #expect(FDConvStore.pendingDeletions(in: list) == [try R9F.entry(made.id, package, root: root, marked: true)])
                #expect(FDConvSession.removeDeletedPackages(storage: here.storage).map(\.lastPathComponent) == [package.lastPathComponent])
                #expect(!R9F.exists(package) && R9F.exists(twin))
            }
        }
    }

    // MARK: The Package Root

    /// Review of commit 10, not verified then: `FDConvSession.packageRoot` was a plain static variable, read from the
    /// sync actor, the database's queues and the launch clean-up's queue while tests set it. It is kept under a lock now:
    /// read and set from many threads at once, it gives one of the values set (and the thread sanitizer finds no race).
    @Test
    func `the package root is read and set from many threads at once`() async throws {
        let original = FDConvSession.packageRoot
        defer { FDConvSession.packageRoot = original }
        let roots = (0 ..< 4).map { FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-root-\($0)", isDirectory: true) }
        await withTaskGroup(of: Void.self) { group in
            for index in 0 ..< 8 {
                group.addTask {
                    for step in 0 ..< 500 {
                        if index.isMultiple(of: 2) {
                            let root = roots[(index + step) % roots.count]
                            FDConvSession.packageRoot = { root }
                        } else {
                            _ = try? FDConvSession.packageRoot()
                        }
                    }
                }
            }
        }
        #expect(try roots.contains(FDConvSession.packageRoot()))
    }
}
