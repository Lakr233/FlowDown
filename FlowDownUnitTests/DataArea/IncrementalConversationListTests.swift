import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing
import UIKit

/// The conversation list follows the files one change at a time: what is read, written, published and redrawn for an
/// external change is that change, a row only goes when its package is gone from the disk, and a package the app cannot
/// use has a row of its own.
@Suite(.serialized, .globalAppState)
struct IncrementalConversationListTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias Conv = ConversationIndexTests

    static let day: Int64 = 86_400_000

    /// The index of one data area with its folders, looked at by hand (no watching), so every step is exact.
    final class Bench {
        let area: any DataArea
        let index: ConversationIndex
        let reconciler: ConversationIndexReconciler
        let changes = DataAreaNotes<ConversationIndexChangeSet>()
        let tree: LocalPackageTree
        var root: URL { area.conversationsURL }

        init(_ area: any DataArea, indexURL: URL? = nil) throws {
            self.area = area
            index = try ConversationIndex(fileURL: indexURL ?? ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            reconciler = ConversationIndexReconciler(area: area, index: index, scanner: Conv.FakeScanner())
            tree = LocalPackageTree(
                conversationsURL: area.conversationsURL, deletedURL: area.deletedURL, queue: DispatchQueue(label: "bench"), descriptorLimit: 0,
            ) { _ in }
        }

        /// The first full pass; what changes later is noted in `changes`.
        func build() async {
            _ = tree.check([.everything])
            _ = reconciler.reconcile(discovery: tree.discovery)
            let changes = changes
            reconciler.start(initialFullBuild: false, onChange: { changes.add($0) })
            await reconciler.drain()
            // The fake scanner's empty listing was one full pass; the area is local, so the disk decides.
            _ = reconciler.reconcile(discovery: tree.discovery)
        }

        @discardableResult
        func look(_ places: Set<LocalPackageTree.Place> = [.everything]) -> (delta: DataAreaDelta, stats: ConversationIndexReconciler.ReconcileStats) {
            let delta = tree.check(places)
            var stats = reconciler.reconcile(delta: delta)
            // The live scanner lists everything again when a marker went away.
            if !delta.removedDeletedIds.isEmpty { stats = reconciler.reconcile(discovery: tree.discovery) }
            return (delta, stats)
        }

        func entries() throws -> [ConversationIndexEntry] { try index.allEntries().sorted { $0.id < $1.id } }

        func close() {
            tree.stop()
            reconciler.stopAndWait()
            index.close()
        }
    }

    @discardableResult
    static func write(_ id: String = F.newId(), title: String, ms: Int64, text: String = "hello", root: URL) throws -> URL {
        try Conv.writeConversation(id: id, title: title, messages: [("u1", "user", text), ("a1", "assistant", "reply")], creationMs: ms, root: root)
    }

    static func path(_ package: URL, _ root: URL) throws -> String { try #require(FDConvStore.relativePath(ofPackage: package, root: root)) }

    /// Another process (the Files app) changes a file without telling anyone.
    static func append(_ text: String, to package: URL, ms: Int64) throws {
        let jsonl = ConversationPackage.jsonlURL(package: package)
        let before = try FileManager.default.attributesOfItem(atPath: jsonl.path)[.modificationDate] as? Date ?? Date()
        try DataAreaFiles.append(ConvArea.user(F.newId(), parent: "a1", ms: ms, text: text), to: jsonl)
        try FileManager.default.setAttributes([.modificationDate: before.addingTimeInterval(2)], ofItemAtPath: jsonl.path)
    }

    static func corrupt(_ package: URL) throws -> Data {
        let garbage = Data("not a conversation \(UUID().uuidString)\n".utf8)
        try garbage.write(to: ConversationPackage.jsonlURL(package: package))
        return garbage
    }

    // MARK: One Change

    @Test
    func `one external add, change, rename and delete reads one package and changes one row`() async throws {
        try await DataAreaSandbox.withAsync("delta-one") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            defer { bench.close() }
            for number in 0 ..< 12 { try Self.write(title: "Kept \(number)", ms: F.creationMs + Int64(number) * Self.day, root: bench.root) }
            await bench.build()
            #expect(try bench.entries().count == 12)
            let reads = DataAreaNotes<String>()
            let originalProbe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = originalProbe }
            let rootPath = area.rootURL.standardizedFileURL.path
            DataAreaFiles.accessProbe = { if $0.standardizedFileURL.path.hasPrefix(rootPath), $0.path.contains(".fdconv") { reads.add($0.path) } }

            func step(_ body: () throws -> Void) throws -> (ConversationIndexChangeSet, reads: Int, parsed: Int) {
                try body()
                let published = bench.changes.all.count
                let read = reads.all.count
                let stats = bench.look().stats
                try #require(bench.changes.all.count == published + 1, "one change is published once")
                return (bench.changes.all[published], reads.all.count - read, stats.parsedCount)
            }

            let id = F.newId()
            var package = URL(fileURLWithPath: "/")
            let added = try step { package = try Self.write(id, title: "Added", ms: F.creationMs + 5000, root: bench.root) }
            #expect(added.0.upserted.map(\.id) == [id] && added.0.addedIds == [id] && added.0.removedIds.isEmpty)
            #expect(added.0.summary == "+1 ~0 -0 !0")
            #expect(added.reads == 1 && added.parsed == 1)

            var appendReads = 0
            let changed = try step {
                let before = reads.all.count
                try Self.append("changed elsewhere", to: package, ms: F.creationMs + 9000)
                appendReads = reads.all.count - before
            }
            #expect(changed.0.upserted.map(\.id) == [id] && changed.0.addedIds.isEmpty && changed.0.removedIds.isEmpty)
            #expect(changed.0.upserted.first?.lastMessagePreview == "changed elsewhere")
            #expect(changed.parsed == 1 && changed.reads - 0 <= 1 + appendReads)

            let moved = package.deletingLastPathComponent().appendingPathComponent("Renamed.fdconv", isDirectory: true)
            let renamed = try step { try FileManager.default.moveItem(at: package, to: moved) }
            #expect(renamed.0.upserted.map(\.id) == [id] && renamed.0.addedIds.isEmpty && renamed.0.removedIds.isEmpty, "a rename keeps the row")
            #expect(renamed.0.upserted.first?.packagePath.hasSuffix("/Renamed.fdconv") == true)
            #expect(renamed.reads == 1 && renamed.parsed == 1)

            let deleted = try step { try FileManager.default.removeItem(at: moved) }
            #expect(deleted.0.removedIds == [id] && deleted.0.upserted.isEmpty)
            #expect(deleted.0.summary == "+0 ~0 -1 !0")
            #expect(deleted.reads == 0 && deleted.parsed == 0)
            #expect(try bench.entries().count == 12)

            let quiet = bench.changes.all.count
            #expect(bench.look().delta.isEmpty)
            #expect(bench.changes.all.count == quiet, "nothing changed, nothing is published")
        }
    }

    // MARK: Same Result as a Rebuild

    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The rows as a rebuilt index would have them: a conversation whose file was damaged while the app knew it keeps
    /// its title until then, a rebuilt index only knows the file.
    static func comparable(_ bench: Bench) throws -> [String] {
        let unreadable = Set(bench.reconciler.unreadablePackagePaths)
        return try bench.entries().map { entry in
            guard !unreadable.contains(entry.packagePath) else { return "unreadable \(entry.packagePath)" }
            return [
                entry.id, entry.packagePath, entry.title ?? "-", entry.lastMessagePreview ?? "-", "\(entry.createdMs)", "\(entry.lastActivityMs)",
                "\(entry.rowCount)", "\(entry.jsonlSize)", "\(entry.jsonlMtimeMs)", "\(entry.isDownloaded)",
            ].joined(separator: "|")
        }.sorted()
    }

    @Test(arguments: [UInt64(1), 2, 3, 4])
    func `any sequence of changes gives the same rows as a full rebuild`(seed: UInt64) async throws {
        try await DataAreaSandbox.withAsync("delta-random-\(seed)") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            defer { bench.close() }
            var random = Seeded(state: seed)
            var packages: [URL] = []
            var damaged: [URL: Data] = [:]
            var marked: [String] = []
            var clock = F.creationMs
            for number in 0 ..< 6 { packages.append(try Self.write(title: "Start \(number)", ms: F.creationMs + Int64(number) * Self.day * 9, root: bench.root)) }
            await bench.build()

            for step in 0 ..< 60 {
                clock += 7000
                let pick = packages.isEmpty ? nil : Int.random(in: 0 ..< packages.count, using: &random)
                switch (Int.random(in: 0 ..< 9, using: &random), pick) {
                case (0, _), (1, _), (_, nil):
                    packages.append(try Self.write(title: "Added \(step)", ms: F.creationMs + Int64.random(in: 0 ..< 60, using: &random) * Self.day + Int64(step) * 1000, root: bench.root))
                case let (2, at?):
                    damaged[packages[at]] = nil
                    try FileManager.default.removeItem(at: packages.remove(at: at))
                case let (3, at?) where damaged[packages[at]] == nil:
                    try Self.append("step \(step)", to: packages[at], ms: clock)
                case let (4, at?):
                    let to = packages[at].deletingLastPathComponent().appendingPathComponent("Moved \(step).fdconv", isDirectory: true)
                    try FileManager.default.moveItem(at: packages[at], to: to)
                    damaged[to] = damaged.removeValue(forKey: packages[at])
                    packages[at] = to
                case let (5, at?) where damaged[packages[at]] == nil:
                    let jsonl = ConversationPackage.jsonlURL(package: packages[at])
                    damaged[packages[at]] = try Data(contentsOf: jsonl)
                    _ = try Self.corrupt(packages[at])
                case let (6, at?):
                    if let good = damaged.removeValue(forKey: packages[at]) {
                        try good.write(to: ConversationPackage.jsonlURL(package: packages[at]))
                    }
                case let (7, at?):
                    let copy = packages[at].deletingLastPathComponent().appendingPathComponent("Copy \(step).fdconv", isDirectory: true)
                    try FileManager.default.copyItem(at: packages[at], to: copy)
                    damaged[copy] = damaged[packages[at]]
                    packages.append(copy)
                default:
                    if let id = marked.popLast() {
                        try FileManager.default.removeItem(at: ConversationDeletion.markerURL(root: bench.root, conversationId: id))
                    } else if let id = try bench.entries().first(where: { $0.problem == nil })?.id {
                        try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: bench.root, conversationId: id), deletedAt: .max)
                        marked.append(id)
                    }
                }
                bench.look()
                guard step % 4 == 3 else { continue }

                let fresh = try Bench(area, indexURL: sandbox.folder.appendingPathComponent("rebuilt-\(step)/index.sqlite"))
                _ = fresh.tree.check([.everything])
                _ = fresh.reconciler.reconcile(discovery: fresh.tree.discovery)
                let (kept, rebuilt) = try (Self.comparable(bench), Self.comparable(fresh))
                fresh.close()
                #expect(kept == rebuilt, "seed \(seed), step \(step)")
                guard kept == rebuilt else { return }
            }
        }
    }

    @Test
    func `deleting the index and opening it again gives the same list`() async throws {
        try await DataAreaSandbox.withAsync("delta-relaunch") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            var packages: [URL] = []
            for number in 0 ..< 5 { packages.append(try Self.write(title: "Row \(number)", ms: F.creationMs + Int64(number) * Self.day * 20, root: bench.root)) }
            _ = try Self.corrupt(packages[1])
            try FileManager.default.copyItem(at: packages[2], to: packages[2].deletingLastPathComponent().appendingPathComponent("Copy.fdconv", isDirectory: true))
            await bench.build()
            let before = try bench.entries()
            #expect(before.count == 6)
            #expect(before.compactMap(\.problem).count == 2)
            bench.close()

            try FileManager.default.removeItem(at: ConversationIndex.defaultFileURL(for: area).deletingLastPathComponent())
            let again = try Bench(area)
            defer { again.close() }
            #expect(again.index.needsFullRebuild)
            await again.build()
            #expect(try again.entries() == before)
        }
    }

    // MARK: Packages the App Cannot Use

    @Test
    func `a damaged package has one row of its own, is never changed, and gives way to its conversation once fixed`() async throws {
        try await DataAreaSandbox.withAsync("delta-damaged") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            defer { bench.close() }
            for number in 0 ..< 4 { try Self.write(title: "Kept \(number)", ms: F.creationMs + Int64(number) * Self.day, root: bench.root) }
            await bench.build()
            let kept = try bench.entries()

            let id = F.newId()
            let package = try Self.write(id, title: "Was Fine", ms: F.creationMs + 3000, root: bench.root)
            let good = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let garbage = try Self.corrupt(package)
            bench.look()
            var change = try #require(bench.changes.all.last)
            let row = try #require(change.upserted.first)
            #expect(change.upserted.count == 1 && change.removedIds.isEmpty)
            #expect(row.problem == .unreadable && row.title == package.lastPathComponent)
            #expect(row.id.hasPrefix(ConversationIndex.brokenIdPrefix) && row.isDownloaded, "never taken for one to download")
            #expect(change.summary == "+1 ~0 -0 !1")
            #expect(try bench.entries().filter { $0.problem == nil } == kept, "no other row changed")
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == garbage, "the file is left as it is")

            try good.write(to: ConversationPackage.jsonlURL(package: package))
            bench.look()
            change = try #require(bench.changes.all.last)
            #expect(change.removedIds == [row.id] && change.upserted.map(\.id) == [id])
            #expect(change.replacedPlaceholders == [row.id: id])

            // Damaged while it is known: it keeps its title, with a red dot.
            _ = try Self.corrupt(package)
            bench.look()
            #expect(try bench.index.entry(id: id)?.title == "Was Fine")
            #expect(try bench.reconciler.unreadablePackagePaths == [Self.path(package, bench.root)])

            try FileManager.default.removeItem(at: package)
            bench.look()
            #expect(try bench.entries() == kept)
            #expect(bench.reconciler.unreadablePackagePaths.isEmpty)
        }
    }

    @Test
    func `of two packages of one conversation the newer is used, the other has a row, and neither is changed`() async throws {
        try await DataAreaSandbox.withAsync("delta-duplicate") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            defer { bench.close() }
            let id = F.newId()
            let first = try Self.write(id, title: "Twice", ms: F.creationMs, root: bench.root)
            await bench.build()

            let second = first.deletingLastPathComponent().appendingPathComponent("Second.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: first, to: second)
            try Self.append("newer", to: second, ms: F.creationMs + 50000)
            let contents = try [first, second].map { try Data(contentsOf: ConversationPackage.jsonlURL(package: $0)) }
            bench.look()
            #expect(try bench.index.entry(id: id)?.packagePath == Self.path(second, bench.root))
            let other = try #require(try bench.entries().first { $0.problem == .duplicate })
            #expect(try other.packagePath == Self.path(first, bench.root) && other.title == first.lastPathComponent)
            #expect(try [first, second].map { try Data(contentsOf: ConversationPackage.jsonlURL(package: $0)) } == contents)

            try FileManager.default.removeItem(at: second)
            bench.look()
            #expect(try bench.entries().map(\.id) == [id], "the one left stands for the conversation again")
            #expect(try bench.index.entry(id: id)?.packagePath == Self.path(first, bench.root))
        }
    }

    // MARK: iCloud's Listing

    @Test
    func `a package missing from iCloud's listing keeps its row until it is gone from the disk`() async throws {
        try await DataAreaSandbox.withAsync("delta-absent") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let scanner = Conv.FakeScanner()
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            defer {
                reconciler.stopAndWait()
                index.close()
            }
            let root = area.conversationsURL
            let id = F.newId()
            let package = try Self.write(id, title: "Made Here", ms: F.creationMs, root: root)
            let path = try Self.path(package, root)
            let evicted = ConversationPackage.packageURL(root: root, conversationId: F.newId(), creationMilliseconds: F.creationMs + Self.day)
            let placeholder = try F.placeholder(for: evicted)
            let evictedPath = try Self.path(evicted, root)
            _ = reconciler.reconcile(discovery: LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            let before = try index.allEntries()
            #expect(before.count == 2)

            // Not listed: by a whole listing (the first after launch), and by an update that says "removed".
            #expect(!reconciler.reconcile(discovery: DataAreaDiscovery()).changed)
            _ = reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path, evictedPath]))
            #expect(try index.allEntries() == before)

            // A listing behind the disk: not downloaded, or an older size and date.
            for stale in [(false, Int64(-1), Int64(-1)), (true, 10, 1000)] {
                let old = DataAreaPackageSnapshot(relativePath: path, packageURL: package, isDownloaded: stale.0, jsonlSize: stale.1, jsonlMtimeMs: stale.2)
                _ = reconciler.reconcile(delta: DataAreaDelta(packages: [old]))
                _ = reconciler.reconcile(discovery: DataAreaDiscovery(packages: [old]))
                #expect(try index.allEntries() == before)
            }

            // The disk cannot be read: nothing follows from it.
            let month = root.appendingPathComponent(String(path.prefix(7)), isDirectory: true)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: month.path)
            _ = reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path]))
            _ = reconciler.reconcile(discovery: DataAreaDiscovery())
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: month.path)
            #expect(try index.allEntries() == before)

            // Really gone (deleted on another device): the row goes, by an update or a whole listing.
            try FileManager.default.removeItem(at: package)
            _ = reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path]))
            #expect(try index.entry(id: id) == nil)
            try FileManager.default.removeItem(at: placeholder)
            _ = reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.allEntries().isEmpty)
        }
    }

    @Test
    func `a deletion marker removes a row whatever the listing says, and a late listing does not bring it back`() async throws {
        try await DataAreaSandbox.withAsync("delta-marker") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: Conv.FakeScanner())
            defer {
                reconciler.stopAndWait()
                index.close()
            }
            let root = area.conversationsURL
            let id = F.newId()
            let package = try Self.write(id, title: "Deleted", ms: F.creationMs, root: root)
            let listing = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL)
            _ = reconciler.reconcile(discovery: listing)
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: root, conversationId: id), deletedAt: .max)
            _ = reconciler.reconcile(delta: DataAreaDelta(addedDeletedIds: [id]))
            #expect(try index.allEntries().isEmpty)

            try FileManager.default.removeItem(at: package)
            let path = try Self.path(package, root)
            let late = DataAreaPackageSnapshot(relativePath: path, packageURL: package, isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1)
            _ = reconciler.reconcile(discovery: listing)
            _ = reconciler.reconcile(discovery: DataAreaDiscovery(packages: [late]))
            _ = reconciler.reconcile(delta: DataAreaDelta(packages: [late]))
            #expect(try index.allEntries().isEmpty)
            #expect(try index.allDeletedIds() == [id])

            // Deleted while evicted, its placeholder still on the disk: no "downloading" row under its path.
            try F.placeholder(for: package)
            _ = reconciler.reconcile(delta: DataAreaDelta(packages: [late]))
            _ = reconciler.reconcile(discovery: DataAreaDiscovery(packages: [late]))
            _ = reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.allEntries().isEmpty)
        }
    }

    @Test
    func `a package without its conversation file has a red dot instead of a row that looks fine`() async throws {
        try await DataAreaSandbox.withAsync("delta-incomplete") { sandbox in
            let areas: [any DataArea] = try [ConvArea.area(sandbox), ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())]
            for area in areas {
                let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
                let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: Conv.FakeScanner())
                defer {
                    reconciler.stopAndWait()
                    index.close()
                }
                let root = area.conversationsURL
                let id = F.newId()
                let package = try Self.write(id, title: "Emptied", ms: F.creationMs, root: root)
                let path = try Self.path(package, root)
                _ = reconciler.reconcile(discovery: LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
                #expect(reconciler.unreadablePackagePaths.isEmpty)
                try FileManager.default.removeItem(at: ConversationPackage.jsonlURL(package: package))
                _ = reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path]))
                #expect(try index.entry(id: id)?.title == "Emptied")
                #expect(reconciler.unreadablePackagePaths == [path])
                _ = reconciler.reconcile(discovery: DataAreaDiscovery())
                #expect(reconciler.unreadablePackagePaths == [path])
                #expect(FileManager.default.fileExists(atPath: package.path), "left as it is")
                try FileManager.default.removeItem(at: package)
                _ = reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path]))
                #expect(try index.allEntries().isEmpty && reconciler.unreadablePackagePaths.isEmpty)
            }
        }
    }

    @Test
    func `an update of iCloud's listing names only its items and keeps what is said of the whole area`() throws {
        try DataAreaSandbox.with("delta-listing") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let root = area.conversationsURL
            typealias Item = UbiquitousMetadataPackageScanner.MetadataItemSnapshot
            let packages = (0 ..< 3).map { ConversationPackage.packageURL(root: root, conversationId: F.newId(), creationMilliseconds: F.creationMs + Int64($0) * Self.day) }
            for package in packages { _ = try F.placeholder(for: package) }
            let failure = NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: "no room"])
            func item(_ url: URL, error: Error? = nil, quota: Bool = false, uploaded: Bool? = nil) -> Item {
                Item(url: url, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded, isQuotaError: quota, isUploaded: uploaded, downloadingError: error)
            }
            let paths = try packages.map { try Self.path($0, root) }
            var listing = UbiquitousPackageListing(conversationsURL: root, deletedURL: area.deletedURL)
            let all = listing.reset(to: [item(packages[0], error: failure), item(packages[1], quota: true, uploaded: false)])
            #expect(Set(all.packages.map(\.relativePath)) == Set(paths.prefix(2)))
            #expect(listing.hasStorageQuotaError && listing.pendingUploadCount == 1)

            let addedUpdate = listing.apply(added: [item(packages[2])], changed: [], removed: [])
            let added = try #require(addedUpdate)
            #expect(added.packages.map(\.relativePath) == [paths[2]] && added.removedPaths.isEmpty)
            #expect(added.downloadFailures == [paths[0]: "no room"], "every failure is told, not only the item's")
            #expect(added.hasStorageQuotaError == true)

            let recoveredUpdate = listing.apply(added: [], changed: [item(packages[0]), item(packages[1], uploaded: true)], removed: [])
            let recovered = try #require(recoveredUpdate)
            #expect(recovered.downloadFailures == [:] && recovered.hasStorageQuotaError == false && listing.pendingUploadCount == 0)

            let removedUpdate = listing.apply(added: [], changed: [], removed: [packages[2]])
            let removed = try #require(removedUpdate)
            #expect(removed.packages.isEmpty && removed.removedPaths == [paths[2]])

            let renamed = listing.apply(added: [], changed: [item(packages[2])], removed: [])
            #expect(renamed == nil, "an item under a new path: everything is looked at")
        }
    }

    // MARK: Watching

    @Test
    func `the folders tell of changes nobody announced, and every descriptor is closed`() async throws {
        try await DataAreaSandbox.withAsync("delta-watch") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let known = try Self.write(title: "Known", ms: F.creationMs, root: root)
            let openBefore = LocalPackageTree.openDescriptorCount
            let scanner = LocalDirectoryPackageScanner(area: area)
            let listings = DataAreaNotes<DataAreaDiscovery>()
            let deltas = DataAreaNotes<DataAreaDelta>()
            scanner.start(onUpdate: { listings.add($0) }, onDelta: { deltas.add($0) })
            try await ConvTest.waitUntil(timeout: .seconds(15)) { listings.all.count == 1 }
            #expect(listings.all[0].packages.count == 1)
            // Conversations, Deleted, one month, one day.
            #expect(LocalPackageTree.openDescriptorCount - openBefore == 4)

            // Prepared outside the data area and moved in, uncoordinated, into a month that is not there yet.
            let outside = sandbox.folder.appendingPathComponent("outside", isDirectory: true)
            let made = try Self.write(title: "Dropped In", ms: F.creationMs + Self.day * 40, root: outside)
            let path = try Self.path(made, outside)
            let target = root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: made, to: target)
            try await ConvTest.waitUntil(timeout: .seconds(15)) { deltas.all.contains { $0.packages.map(\.relativePath) == [path] } }

            try FileManager.default.removeItem(at: target)
            try await ConvTest.waitUntil(timeout: .seconds(15)) { deltas.all.contains { $0.removedPaths == [path] } }

            // A write inside a package is told of while the conversation is open.
            let knownPath = try Self.path(known, root)
            scanner.setOpenPackages([knownPath])
            try await ConvTest.waitUntil(timeout: .seconds(15)) { LocalPackageTree.openDescriptorCount - openBefore >= 6 }
            let handle = try FileHandle(forWritingTo: ConversationPackage.jsonlURL(package: known))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\n".utf8))
            try handle.close()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { deltas.all.contains { $0.packages.map(\.relativePath) == [knownPath] } }

            // While nothing was watching: one look finds it.
            scanner.setOpenPackages([])
            #expect(listings.all.count == 1, "no change made the whole area be listed again")

            scanner.stop()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { LocalPackageTree.openDescriptorCount == openBefore }
        }
    }

    @Test
    func `a look on becoming active finds what no folder told of`() async throws {
        try await DataAreaSandbox.withAsync("delta-active") { sandbox in
            let openBefore = LocalPackageTree.openDescriptorCount
            let area = try ConvArea.area(sandbox)
            let package = try Self.write(title: "Edited Elsewhere", ms: F.creationMs, root: area.conversationsURL)
            let scanner = LocalDirectoryPackageScanner(area: area)
            let listings = DataAreaNotes<DataAreaDiscovery>()
            let deltas = DataAreaNotes<DataAreaDelta>()
            defer { scanner.stop() }
            scanner.start(onUpdate: { listings.add($0) }, onDelta: { deltas.add($0) })
            try await ConvTest.waitUntil(timeout: .seconds(15)) { listings.all.count == 1 }
            let handle = try FileHandle(forWritingTo: ConversationPackage.jsonlURL(package: package))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\n".utf8))
            try handle.close()
            scanner.checkForChanges()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { !deltas.all.isEmpty }
            #expect(try deltas.all[0].packages.map(\.relativePath) == [Self.path(package, area.conversationsURL)])
            scanner.stop()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { LocalPackageTree.openDescriptorCount == openBefore }
        }
    }

    @Test
    func `descriptors stay under the limit, the newest days are watched, and all of them close`() async throws {
        try await DataAreaSandbox.withAsync("delta-limit") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            for number in 0 ..< 40 { try Self.write(title: "Day \(number)", ms: F.creationMs + Int64(number) * Self.day, root: root) }
            let before = LocalPackageTree.openDescriptorCount
            let limit = 26
            let queue = DispatchQueue(label: "delta-limit")
            let places = DataAreaNotes<LocalPackageTree.Place>()
            let tree = LocalPackageTree(conversationsURL: root, deletedURL: area.deletedURL, queue: queue, descriptorLimit: limit) { places.add($0) }
            _ = queue.sync { tree.check([.everything]) }
            #expect(queue.sync { tree.discovery.packages.count } == 40, "a folder not watched is still listed")
            let used = LocalPackageTree.openDescriptorCount - before
            #expect(used > 0 && used <= limit)

            let newest = try Self.write(title: "Newest", ms: F.creationMs + 39 * Self.day + 60000, root: root)
            try await ConvTest.waitUntil(timeout: .seconds(15)) { places.all.contains(.day(String((try? Self.path(newest, root))?.prefix(18) ?? ""))) }

            let open = queue.sync { () -> Int in
                tree.setOpenPackages(Set(tree.discovery.packages.map(\.relativePath)))
                return LocalPackageTree.openDescriptorCount - before
            }
            _ = open
            try await ConvTest.waitUntil(timeout: .seconds(15)) { LocalPackageTree.openDescriptorCount - before <= limit }

            tree.stop()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { LocalPackageTree.openDescriptorCount == before }
        }
    }

    // MARK: List and Sidebar

    @MainActor
    static func withList(_ label: String, _ body: @MainActor (DataAreaSandbox, any DataArea) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL
        let source = FDConvSession.packageRootSource
        let prepare = ConversationManager.prepareDataAreaAtLaunch
        let scanner = ConversationManager.makePackageScanner
        let autoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        ConversationManager.makePackageScanner = { LocalDirectoryPackageScanner(area: $0) }
        ChatSelection.shared.select(.none)
        await ConversationManager.shared.files.resetAndStopReconciler()
        try? await Task.sleep(for: .milliseconds(20))
        defer {
            ConversationManager.prepareDataAreaAtLaunch = prepare
            ConversationManager.makePackageScanner = scanner
            FDConvSession.packageRootSource = source
            ConversationManager.shared.files.reset()
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = autoCreate
            ConversationManager.shared.scanAll()
        }
        try await body(sandbox, area)
        await ConversationManager.shared.files.resetAndStopReconciler()
    }

    @Test @MainActor
    func `one changed file redraws one sidebar row, and the others and the selection stay`() async throws {
        try await Self.withList("delta-sidebar") { _, area in
            let manager = ConversationManager.shared
            let root = area.conversationsURL
            var ids: [String] = []
            var packages: [URL] = []
            for number in 0 ..< 6 {
                ids.append(F.newId())
                packages.append(try Self.write(ids[number], title: "Row \(number)", ms: F.creationMs + Int64(number) * Self.day, root: root))
            }
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value.count == 6 }
            ChatSelection.shared.select(ids[4])

            let sidebar = ConversationSelectionView()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
            window.addSubview(sidebar)
            sidebar.frame = window.bounds
            window.isHidden = false
            defer { window.isHidden = true }
            sidebar.layoutIfNeeded()
            @MainActor func selected() -> String? { sidebar.tableView.indexPathForSelectedRow.flatMap { sidebar.dataSource.itemIdentifier(for: $0) } }
            @MainActor func shown() -> [String] { sidebar.dataSource.snapshot().itemIdentifiers }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { shown().count == 6 && selected() == ids[4] }
            let published = DataAreaNotes<[String]>()
            let watching = manager.conversations.dropFirst().sink { published.add(Array($0.keys)) }
            defer { watching.cancel() }
            let order = shown()

            // Changed: the title of one.
            let jsonl = ConversationPackage.jsonlURL(package: packages[1])
            let record = try #require(ConversationInfo(title: "Renamed Elsewhere").records(parentId: "a1").first)
            try DataAreaFiles.append(ConversationEntry(
                id: record.id, parentId: record.parentId, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + Self.day + 9000), body: record.body,
            ), to: jsonl)
            manager.checkForMissedConversationChanges()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { sidebar.lastReconfiguredIDs == [ids[1]] }
            #expect(shown() == order && selected() == ids[4])

            // Gone, uncoordinated.
            try FileManager.default.removeItem(at: packages[2])
            try await ConvTest.waitUntil(timeout: .seconds(15)) { !shown().contains(ids[2]) }
            #expect(shown() == order.filter { $0 != ids[2] } && selected() == ids[4])
            #expect(sidebar.lastReconfiguredIDs.isEmpty, "a removed row redraws no other")

            // Damaged: only its own row turns red.
            _ = try Self.corrupt(packages[3])
            manager.checkForMissedConversationChanges()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { SidebarConversationRowStatus.current(for: ids[3]) == .unavailable }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { sidebar.lastReconfiguredIDs == [ids[3]] }
            #expect(shown() == order.filter { $0 != ids[2] } && selected() == ids[4])
            #expect(ids.filter { SidebarConversationRowStatus.current(for: $0) != nil } == [ids[3]])

            // The list as published change by change is the one a full publish gives.
            let incremental = Array(manager.conversations.value.keys)
            manager.scanAll()
            #expect(Array(manager.conversations.value.keys) == incremental)
            #expect(published.all.allSatisfy { $0.contains(ids[4]) }, "the open conversation is in every list published")
        }
    }

    @Test @MainActor
    func `the row of a damaged package says why, and nothing opens, changes, deletes or offers it`() async throws {
        try await Self.withList("delta-problem-row") { _, area in
            let manager = ConversationManager.shared
            let root = area.conversationsURL
            let good = F.newId()
            try Self.write(good, title: "Good", ms: F.creationMs, root: root)
            let damaged = try Self.write(title: "Lost", ms: F.creationMs + Self.day, root: root)
            let garbage = try Self.corrupt(damaged)
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value.count == 2 }
            let row = try #require(manager.conversations.value.values.first { $0.id != good })
            #expect(row.title == damaged.lastPathComponent)
            #expect(SidebarConversationRowStatus.current(for: row.id) == .problem(.unreadable))
            #expect(SidebarConversationRowStatus.problem(.unreadable).dotColor == .systemRed)

            manager.editConversation(identifier: row.id) { $0.update(\.title, to: "No") }
            #expect(manager.duplicateConversation(identifier: row.id) == nil)
            manager.deleteConversation(identifier: row.id)
            let ref = MenuConversationRef.from(conversation: row)
            #expect(MenuPlanner.plan(subject: .conversation(ref), place: MenuPlace(screen: .sidebarRow), surface: .contextMenu, facts: .forConversation(row)).isEmpty)
            #expect(manager.usableConversations.map(\.id) == [good])
            #expect(manager.searchConversations(query: "fdconv").isEmpty)
            #expect(manager.snapshotActiveConversations().map(\.id) == [good])
            #expect(manager.downloadingConversationCount == 0 && manager.unreadableConversationCount == 1)

            let session = ConversationSessionManager.shared.session(for: row.id)
            defer { ConversationSessionManager.shared.invalidateSession(for: row.id) }
            await session.waitUntilOpen()
            #expect(session.engine?.openFailureMessage == ConversationPackageProblem.unreadable.reason)
            #expect(session.engine?.isWaitingForDownload == false)

            await manager.files.activeReconciler?.drain()
            #expect(manager.conversations.value[row.id] != nil)
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: damaged)) == garbage)
            #expect(try FileManager.default.contentsOfDirectory(atPath: damaged.path) == [ConversationFileFormat.jsonlFileName])
            #expect((try? FileManager.default.contentsOfDirectory(atPath: area.deletedURL.path))?.isEmpty ?? true, "no marker")
        }
    }

    @Test @MainActor
    func `external removal of an uppercase migrated conversation id removes it from the published list`() async throws {
        try await Self.withList("delta-uppercase-remove") { _, area in
            let manager = ConversationManager.shared
            let root = area.conversationsURL
            let keptId = UUID().uuidString.uppercased()
            let removedId = UUID().uuidString.uppercased()
            try Self.write(keptId, title: "Kept Upper", ms: F.creationMs, root: root)
            let removedPackage = try Self.write(removedId, title: "Removed Upper", ms: F.creationMs + Self.day, root: root)

            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value.count == 2 }
            #expect(manager.conversations.value[removedId.lowercased()] != nil)
            #expect(manager.conversations.value[keptId.lowercased()] != nil)

            try FileManager.default.removeItem(at: removedPackage)
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value[removedId.lowercased()] == nil }
            #expect(Array(manager.conversations.value.keys) == [keptId.lowercased()])
        }
    }

    @Test
    func `iCloud metadata updates avoid full rescans on placeholder transitions, progress ticks and unrelated files`() throws {
        try DataAreaSandbox.with("delta-listing-incremental") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let root = area.conversationsURL
            typealias Item = UbiquitousMetadataPackageScanner.MetadataItemSnapshot
            let package = try Self.write(title: "Downloaded", ms: F.creationMs, root: root)
            let relPath = try Self.path(package, root)
            let placeholder = package.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: package.lastPathComponent))
            let jsonl = ConversationPackage.jsonlURL(package: package)

            var listing = UbiquitousPackageListing(conversationsURL: root, deletedURL: area.deletedURL)
            let notDownloadedPlaceholder = Item(
                url: placeholder,
                downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded,
            )
            _ = listing.reset(to: [notDownloadedPlaceholder])

            // Progress-only update with unchanged tracked metadata produces an empty delta (no disk/index churn).
            let progressUpdate = listing.apply(added: [], changed: [notDownloadedPlaceholder], removed: [])
            let progressTick = try #require(progressUpdate)
            #expect(progressTick.isEmpty)

            // Unrelated file outside Conversations/ and Deleted/ produces an empty delta.
            let modelURL = area.rootURL.appendingPathComponent("Models/sample.fdmodel")
            let unrelatedUpdate = listing.apply(
                added: [],
                changed: [Item(url: modelURL, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent)],
                removed: [],
            )
            let unrelated = try #require(unrelatedUpdate)
            #expect(unrelated.isEmpty)

            // Placeholder -> real package transition in `changed` stays incremental (no nil fallback to full walk).
            let downloadedPackage = Item(url: package, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent)
            let transitionedUpdate = listing.apply(added: [], changed: [downloadedPackage], removed: [])
            let transitioned = try #require(transitionedUpdate)
            #expect(transitioned.packages.map(\.relativePath) == [relPath])
            #expect(transitioned.packages.first?.isDownloaded == true)

            // `conversation.jsonl` materializing in `changed` inside an already-known package stays incremental.
            let downloadedJsonl = Item(url: jsonl, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent)
            let jsonlUpdate = listing.apply(added: [], changed: [downloadedJsonl], removed: [])
            let jsonlArrived = try #require(jsonlUpdate)
            #expect(jsonlArrived.packages.map(\.relativePath) == [relPath])
        }
    }

    @Test
    func `a package damaged with the same size and modification date stays unreadable across a full pass`() async throws {
        try await DataAreaSandbox.withAsync("delta-same-stat-corrupt") { sandbox in
            let area = try ConvArea.area(sandbox)
            let bench = try Bench(area)
            defer { bench.close() }
            let id = F.newId()
            let package = try Self.write(id, title: "Same Stat", ms: F.creationMs, root: bench.root)
            let relPath = try Self.path(package, bench.root)
            await bench.build()

            let jsonl = ConversationPackage.jsonlURL(package: package)
            let originalData = try Data(contentsOf: jsonl)
            let originalMtime = try #require(try FileManager.default.attributesOfItem(atPath: jsonl.path)[.modificationDate] as? Date)
            let sameSizeGarbage = Data(repeating: UInt8(ascii: "X"), count: originalData.count)
            try sameSizeGarbage.write(to: jsonl, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: jsonl.path)

            bench.look()
            #expect(bench.reconciler.unreadablePackagePaths == [relPath])

            // A subsequent full reconcile pass must not clear the unreadable state while the file is still damaged.
            _ = bench.reconciler.reconcile(discovery: LocalDirectoryPackageScanner.scanDirectories(conversationsURL: bench.root, deletedURL: area.deletedURL))
            #expect(bench.reconciler.unreadablePackagePaths == [relPath])
        }
    }
}
