@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 10's fixes of the review of commit 9 (Ato) for the list of pending deletions: a damaged list is moved aside
/// rather than written over, and an unreadable list throws rather than silently overwriting entries (L-b).
@Suite(.serialized, .globalAppState)
struct FDConvReviewNineFilesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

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
}
