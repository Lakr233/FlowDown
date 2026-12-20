import CloudKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 12's fixes of the review of commit 11 (Ato) for the files of deleted conversations: every package whose header
/// names a conversation is listed when its row goes, the one its creation time names or not (L-b); and the order of the
/// listing and the row's removal in a delete from iCloud is checked on the database's own log of statements (L-c).
@Suite(.serialized, .globalAppState)
struct FDConvReviewElevenFilesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias R9F = FDConvReviewNineFilesTests
    typealias R10F = FDConvReviewTenFilesTests

    // MARK: L-b: Every File Of A Conversation

    /// Ato's L-b: with a package under the name the row's creation time gives, no other was looked for; with none there,
    /// only the last package found was listed. A second package of the same conversation stayed for good. Now every
    /// package whose header names the conversation is listed when a delete from iCloud removes the row, and the next
    /// launch removes them all; another conversation's package with the same end of name stays.
    @Test(arguments: [true, false]) @MainActor
    func `every file of a conversation is listed when its row goes from iCloud, and every one is removed`(namedByCreation: Bool) async throws {
        try await R9F.withRoot { root in
            try await SyncTestEnv.with { here in
                here.storage.conversationFilesRoot = { root }
                let made = here.storage.conversationMake { $0.update(\.title, to: "Two files") }
                let creation = try #require(here.storage.conversationWith(identifier: made.id)?.creation)
                let day: TimeInterval = 24 * 60 * 60
                let first = try FDConvStore.open(conversationId: made.id, creation: namedByCreation ? creation : creation.addingTimeInterval(7), root: root).packageURL
                let second = try FDConvStore.open(conversationId: made.id, creation: creation.addingTimeInterval(2 * day + 11), root: root).packageURL
                #expect(FDConvStore.hasPackage(conversationId: made.id, creation: creation, root: root) == namedByCreation)
                #expect(first.deletingLastPathComponent() != second.deletingLastPathComponent(), "in two folders")
                let twinId = String(made.id.prefix(8)) + "-0000-4000-8000-000000000001"
                let twin = try FDConvStore.open(conversationId: twinId, creation: creation.addingTimeInterval(13), root: root).packageURL

                await here.fetch(deletions: [R10F.deletion(of: made)])
                let list = FDConvStore.pendingDeletionsURL(root: root)
                let listed = FDConvStore.pendingDeletions(in: list)
                let expected = [try R9F.entry(made.id, first, root: root, marked: true), try R9F.entry(made.id, second, root: root, marked: true)]
                #expect(Set(listed) == Set(expected) && listed.count == 2, "\(listed)")
                let removed = FDConvSession.removeDeletedPackages(storage: here.storage).map(\.lastPathComponent)
                #expect(Set(removed) == [first.lastPathComponent, second.lastPathComponent], "\(removed)")
                #expect(!R9F.exists(first) && !R9F.exists(second) && R9F.exists(twin) && !R9F.exists(list))
            }
        }
    }

    // MARK: L-c: The File Listed Before The Row Goes, In Order

    /// Ato's L-c: the test of commit 11 read the row from the listing, through `conversationWith`, which could have run
    /// on another connection than the transaction's, and seen the row until the commit whatever the order. Here the
    /// database's own log of statements (WCDB's `traceSQL`, with the connection each ran on: `Storage.traceStatements`)
    /// shows the order and the connection: the file is listed, the read inside the listing on the connection that then
    /// deletes the row (WCDB gives a thread its transaction's connection), the row still there, and only then the row is
    /// deleted. With the listing moved below the deletes, this test and commit 11's both fail (the read sees no row). The
    /// listing's read is found by the delete's connection, between the listing and what it read (review of commit 12).
    @Test @MainActor
    func `a delete from iCloud lists the file before it deletes the row, on the transaction's connection`() async throws {
        try await R9F.withRoot { root in
            try await SyncTestEnv.with { here in
                let made = here.storage.conversationMake { $0.update(\.title, to: "Deleted elsewhere") }
                let package = try R9F.package(of: made.id, in: here.storage, root: root)
                let storage = here.storage
                let id = made.id
                let log = R10F.Notes<Event>()
                storage.traceStatements { connection, sql in log.add(.sql(handle: connection, sql)) }
                storage.conversationFilesRoot = {
                    log.add(.listing)
                    log.add(.rowRead(there: storage.conversationWith(identifier: id) != nil))
                    return root
                }

                await here.fetch(deletions: [R10F.deletion(of: made)])
                let events = log.all
                let listings = events.indices.filter { events[$0] == .listing }
                let deletes = events.indices.filter { events[$0].deletes(Conversation.tableName) }
                #expect(listings.count == 1 && deletes.count == 1, "\(events)")
                guard let listing = listings.first, let delete = deletes.first else { return }
                #expect(listing < delete, "the file is listed before the row is deleted: \(events)")
                #expect(events.contains(.rowRead(there: true)), "\(events)")
                // The read the listing made ran on the connection that deleted the row: it saw the transaction's state.
                // Its statement is found between the listing and what it read, by the connection: one on another
                // connection in between changes nothing (review of commit 12).
                let handle = events[delete].handle
                let readEnd = events.indices.first { if case .rowRead = events[$0] { true } else { false } }
                let reads = readEnd.map { events[listing ..< $0].filter { $0.selects(Conversation.tableName) } } ?? []
                #expect(handle != nil && reads.contains { $0.handle == handle }, "\(events)")
                #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)) == [try R9F.entry(made.id, package, root: root, marked: true)])
            }
        }
    }

    /// What the log of L-c holds: a statement the database ran (and on which connection), the listing of the files, and
    /// what it read of the row.
    enum Event: Equatable, CustomStringConvertible {
        case sql(handle: String, String)
        /// The files are being listed (`conversationFilesRoot` asked for).
        case listing
        /// What the listing read of the row.
        case rowRead(there: Bool)

        var handle: String? { if case let .sql(handle, _) = self { handle } else { nil } }
        var sqlText: String? { if case let .sql(_, text) = self { text.trimmingCharacters(in: .whitespacesAndNewlines) } else { nil } }

        /// A `SELECT` that names `table`.
        func selects(_ table: String) -> Bool {
            guard let text = sqlText else { return false }
            let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
            return words.first?.uppercased() == "SELECT" && words.contains(table)
        }

        /// A `DELETE FROM table`.
        func deletes(_ table: String) -> Bool {
            guard let text = sqlText else { return false }
            let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init).prefix(4)
            guard words.count >= 3, words[0].uppercased() == "DELETE", words[1].uppercased() == "FROM" else { return false }
            return words[2] == table || (words[2].lowercased() == "main" && words.count == 4 && words[3] == table)
        }

        var description: String {
            switch self {
            case let .sql(handle, text): "[\(handle)] \(text)"
            case .listing: "listing"
            case let .rowRead(there): "row read (there: \(there))"
            }
        }
    }
}
