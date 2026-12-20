import Foundation
@testable import Storage
import Testing

/// Step 3, commit 3: deleting a conversation in a data area (mapping 二.12–二.13, `ConversationDeletion`). A delete lists
/// the conversation on this device's list of deletions, writes its marker `Deleted/<id>` (`{"deletedAt":ms}`), removes its
/// package in a coordinated write, and takes it off the list; the launch finishes a delete that stopped half-way. A
/// package is removed only when its conversation has a marker; the marker is never cleaned up, so a package another
/// device brings back late goes again. The one exception: a package holding a record (not erased) written after the
/// delete stays, and the marker goes. An empty or unreadable marker deletes at no particular time and always wins. The
/// markers of two data areas merge both ways without bringing anything back. Every test ends with its data areas
/// scanned.
@Suite(.serialized, .globalAppState)
struct ConversationDeletionTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox
    typealias D = ConversationDeletion

    static let deletedAt = F.creationMs + 60000

    static func relativePath(_ package: URL, _ root: URL) throws -> String { try #require(FDConvStore.relativePath(ofPackage: package, root: root)) }

    @Test
    func `a delete lists the conversation, writes its marker, removes its package, then comes off the list`() throws {
        try Sandbox.with("delete") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let package = try F.package(id: id, entries: ["m1", "m2"], root: root)
            let list = FDConvStore.pendingDeletionsURL(root: root)
            #expect(list.path.hasPrefix(sandbox.directories.local.path), "the list is this device's, never in the data area")
            let marker = D.markerURL(root: root, conversationId: id)
            #expect(marker.deletingLastPathComponent().lastPathComponent == "Deleted" && marker.lastPathComponent == id)

            try FDConvStore.addPendingDeletion(FDConvStore.PendingDeletion(conversationId: id, package: Self.relativePath(package, root), marked: true), in: list)
            #expect(FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [id], "listed first")
            #expect(!F.exists(marker))

            try D.delete(conversationId: id, package: package, root: root, deletedAt: Self.deletedAt)
            #expect(try Data(contentsOf: marker) == Data(#"{"deletedAt":\#(Self.deletedAt)}"#.utf8))
            #expect(D.marker(at: marker) == .deletedAt(Self.deletedAt))
            #expect(!F.exists(package))
            #expect(FDConvStore.pendingDeletions(in: list).isEmpty)

            // Not made again, from its rows or empty.
            #expect(throws: FDConvStore.StoreError.conversationDeleted(id)) { _ = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root) }
            #expect(!F.exists(package))

            // The marker survives every launch; a package another device brings back late (nothing written after the
            // delete) goes again.
            #expect(D.cleanUp(root: root) == D.CleanUp())
            #expect(F.exists(marker))
            let back = try F.package(id: id, entries: ["m1", "m2"], root: root)
            let cleaned = D.cleanUp(root: root)
            #expect(cleaned.removed.map(\.lastPathComponent) == [back.lastPathComponent] && cleaned.cameBack.isEmpty)
            #expect(!F.exists(back) && F.exists(marker))
            #expect(D.marker(at: marker) == .deletedAt(Self.deletedAt))

            // A marker is never moved earlier.
            #expect(try D.writeMarker(at: marker, deletedAt: Self.deletedAt - 1) == false)
            #expect(D.marker(at: marker) == .deletedAt(Self.deletedAt))
        }
    }

    @Test
    func `the launch finishes a delete that stopped half-way, and step 2's entries are decided by the rows`() throws {
        try Sandbox.with("delete-unfinished") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let list = FDConvStore.pendingDeletionsURL(root: root)
            // Listed, then the app stopped before the marker.
            let stopped = F.newId()
            let stoppedPackage = try F.package(id: stopped, entries: ["m1"], root: root)
            // Listed by step 2 before its row was marked: the rows decide.
            let active = F.newId()
            let activePackage = try F.package(id: active, entries: ["m1"], root: root, creationMs: F.creationMs + 1000)
            let removed = F.newId()
            let removedPackage = try F.package(id: removed, entries: ["m1"], root: root, creationMs: F.creationMs + 2000)
            let unknown = F.newId()
            let unknownPackage = try F.package(id: unknown, entries: ["m1"], root: root, creationMs: F.creationMs + 3000)
            try FDConvStore.addPendingDeletions([
                FDConvStore.PendingDeletion(conversationId: stopped, package: Self.relativePath(stoppedPackage, root), marked: true),
                FDConvStore.PendingDeletion(conversationId: active, package: Self.relativePath(activePackage, root)),
                FDConvStore.PendingDeletion(conversationId: removed, package: Self.relativePath(removedPackage, root)),
                FDConvStore.PendingDeletion(conversationId: unknown, package: Self.relativePath(unknownPackage, root)),
            ], in: list)

            let now = ConvArea.creation(Self.deletedAt)
            let result = D.cleanUp(root: root, rows: { (active: [active], removed: [removed]) }, now: now)
            #expect(Set(result.markersWritten) == [stopped, removed])
            #expect(Set(result.removed.map(\.lastPathComponent)) == [stoppedPackage.lastPathComponent, removedPackage.lastPathComponent])
            #expect(result.stillListed == [unknown])
            #expect(D.marker(at: D.markerURL(root: root, conversationId: stopped)) == .deletedAt(Self.deletedAt))
            #expect(!F.exists(stoppedPackage) && !F.exists(removedPackage))
            #expect(F.exists(activePackage) && D.marker(at: D.markerURL(root: root, conversationId: active)) == nil, "an active row: not deleted")
            #expect(F.exists(unknownPackage) && D.marker(at: D.markerURL(root: root, conversationId: unknown)) == nil, "no row: nothing decided")
            #expect(FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [unknown])
            try FileManager.default.removeItem(at: list)
        }
    }

    @Test
    func `a record written after the delete on another device keeps the conversation`() throws {
        try Sandbox.with("delete-came-back") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            // Deleted here at `deletedAt`; another device that had not seen the delete wrote a turn after it.
            let back = F.newId()
            var file = try F.jsonl(id: back, entries: ["m1"])
            file = try ConversationFileWriter.appending(ConvArea.user("later", parent: "m1", ms: Self.deletedAt + 5, text: "still here"), to: file)
            let backPackage = ConversationPackage.packageURL(root: root, conversationId: back, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: file, attachments: [:], to: backPackage)
            try D.writeMarker(at: D.markerURL(root: root, conversationId: back), deletedAt: Self.deletedAt)

            // A record after the delete that is erased counts for nothing.
            let erased = F.newId()
            var erasedFile = try F.jsonl(id: erased, entries: ["m1"], creationMs: F.creationMs + 1000)
            let line = try ConversationLine(encoding: ConvArea.user("later", parent: "m1", ms: Self.deletedAt + 5, text: "erased"))
            erasedFile.append(ConversationLine(json: ConversationErasure.erasedJSON(line.json, rev: Self.deletedAt + 6)).raw)
            erasedFile.append(0x0A)
            let erasedPackage = ConversationPackage.packageURL(root: root, conversationId: erased, creationMilliseconds: F.creationMs + 1000)
            try ConversationPackage.write(jsonl: erasedFile, attachments: [:], to: erasedPackage)
            try D.writeMarker(at: D.markerURL(root: root, conversationId: erased), deletedAt: Self.deletedAt)

            // A marker that says no time (empty, or written by hand) always wins, whatever the records.
            let forever = F.newId()
            var foreverFile = try F.jsonl(id: forever, entries: ["m1"], creationMs: F.creationMs + 2000)
            foreverFile = try ConversationFileWriter.appending(ConvArea.user("later", parent: "m1", ms: Self.deletedAt + 5, text: "too late"), to: foreverFile)
            let foreverPackage = ConversationPackage.packageURL(root: root, conversationId: forever, creationMilliseconds: F.creationMs + 2000)
            try ConversationPackage.write(jsonl: foreverFile, attachments: [:], to: foreverPackage)
            let foreverMarker = D.markerURL(root: root, conversationId: forever)
            try Data().write(to: foreverMarker)
            let garbled = F.newId()
            let garbledPackage = try F.package(id: garbled, entries: ["m1"], root: root, creationMs: F.creationMs + 3000)
            try Data("not json".utf8).write(to: D.markerURL(root: root, conversationId: garbled))
            #expect(D.marker(at: foreverMarker) == .deletedAt(.max))
            #expect(D.deletedAt(markerData: Data("not json".utf8)) == .max)

            let result = D.cleanUp(root: root)
            #expect(result.cameBack == [back])
            #expect(F.exists(backPackage) && !F.exists(D.markerURL(root: root, conversationId: back)), "the package stays, the marker goes")
            #expect(Set(result.removed.map(\.lastPathComponent)) == Set([erasedPackage, foreverPackage, garbledPackage].map(\.lastPathComponent)))
            #expect(F.exists(foreverMarker), "markers stay")
            let store = try FDConvStore.open(conversationId: back, creation: ConvArea.creation(), root: root)
            #expect(store.tree.entry(id: "later") != nil)
            store.close()
        }
    }

    /// A package or a marker not downloaded is never removed nor decided on: its download is asked for.
    @Test
    func `nothing not downloaded is removed or decided on`() throws {
        try Sandbox.with("delete-placeholders") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            // Its marker here, its package not downloaded.
            let away = F.newId()
            let awayPackage = ConversationPackage.packageURL(root: root, conversationId: away, creationMilliseconds: F.creationMs)
            let awayPlaceholder = try F.placeholder(for: awayPackage)
            try D.writeMarker(at: D.markerURL(root: root, conversationId: away), deletedAt: Self.deletedAt)
            // Its package here, its marker not downloaded.
            let here = F.newId()
            let herePackage = try F.package(id: here, entries: ["m1"], root: root, creationMs: F.creationMs + 1000)
            let markerPlaceholder = try F.placeholder(for: D.markerURL(root: root, conversationId: here))

            #expect(D.marker(at: D.markerURL(root: root, conversationId: here)) == .notDownloaded)
            let result = D.cleanUp(root: root)
            #expect(result.removed.isEmpty && result.cameBack.isEmpty)
            #expect(F.exists(awayPlaceholder) && F.exists(herePackage) && F.exists(markerPlaceholder))
            #expect(downloads.all.contains(here), "the marker's download is asked for")
        }
    }

    /// The markers of the local and the iCloud data area merge both ways (the switch between them is commit 6's): each
    /// side ends with the later marker, none is removed or moved earlier, a marker not downloaded waits, and merging again
    /// writes nothing. Merged before the clean-up, nothing deleted on one side comes back from the other.
    @Test
    func `the markers of two data areas merge both ways and nothing deleted comes back`() throws {
        try Sandbox.with("delete-two-areas") { sandbox in
            let downloads = DataAreaNotes<String>()
            let local = try ConvArea.area(sandbox)
            let cloud = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let ids = (1 ... 5).map { String(format: "00000000-0000-0000-0000-%012d", $0) }
            let (a, b, c, d, e) = (ids[0], ids[1], ids[2], ids[3], ids[4])
            let t = Self.deletedAt
            func marker(_ area: any DataArea, _ id: String) -> URL { area.deletedURL.appendingPathComponent(id, isDirectory: false) }
            try D.writeMarker(at: marker(local, a), deletedAt: t + 100)
            try D.writeMarker(at: marker(local, b), deletedAt: .max)
            try D.writeMarker(at: marker(local, c), deletedAt: t + 50)
            try D.writeMarker(at: marker(cloud, a), deletedAt: t + 200)
            try D.writeMarker(at: marker(cloud, c), deletedAt: t + 10)
            try D.writeMarker(at: marker(cloud, d), deletedAt: t + 300)
            try F.placeholder(for: marker(cloud, e))
            // In iCloud, conversation c went on after its delete there (t + 10), before the delete here (t + 50).
            var file = try F.jsonl(id: c, entries: ["m1"])
            file = try ConversationFileWriter.appending(ConvArea.user("on", parent: "m1", ms: t + 30, text: "before the delete here"), to: file)
            let cPackage = ConversationPackage.packageURL(root: cloud.conversationsURL, conversationId: c, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: file, attachments: [:], to: cPackage)
            let bPackage = try F.package(id: b, entries: ["m1"], root: cloud.conversationsURL, creationMs: F.creationMs + 1000)

            let merge = try D.mergeMarkers(of: local, and: cloud)
            #expect(merge.written == ["first/\(a)", "second/\(b)", "second/\(c)", "first/\(d)"])
            #expect(merge.waiting == [e])
            #expect(downloads.all.contains(e))
            for area in [local, cloud] as [any DataArea] {
                #expect(D.marker(at: marker(area, a)) == .deletedAt(t + 200))
                #expect(D.marker(at: marker(area, b)) == .deletedAt(.max))
                #expect(D.marker(at: marker(area, c)) == .deletedAt(t + 50))
                #expect(D.marker(at: marker(area, d)) == .deletedAt(t + 300))
            }
            #expect(try Data(contentsOf: marker(cloud, b)).isEmpty, "a marker at no particular time stays one")
            #expect(!F.exists(marker(local, e)), "a marker not downloaded waits")
            #expect(try D.mergeMarkers(of: local, and: cloud).written.isEmpty, "merging again writes nothing")

            let cleaned = D.cleanUp(root: cloud.conversationsURL)
            #expect(Set(cleaned.removed.map(\.lastPathComponent)) == [cPackage.lastPathComponent, bPackage.lastPathComponent])
            #expect(cleaned.cameBack.isEmpty, "the later marker from the other side: nothing comes back")
            #expect(!F.exists(cPackage) && !F.exists(bPackage))
            #expect(F.exists(marker(cloud, c)) && F.exists(marker(local, c)))
        }
    }
}
