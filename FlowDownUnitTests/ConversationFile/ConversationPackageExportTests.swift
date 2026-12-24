import Foundation
import os
@testable import Storage
import Testing

/// A conversation's file handed to the user (`ConversationPackageExport`), and one taken in
/// (`FilesConversationChange.importPackage`).
@Suite(.serialized, .globalAppState)
struct ConversationPackageExportTests {
    typealias F = DataAreaFixtures
    typealias C = AttachmentCleanupTests
    typealias Sandbox = DataAreaSandbox

    private static let limit: TimeInterval = 5

    /// The conversation's file outside of the app.
    private static func export(_ place: C.Place, to sandbox: Sandbox, _ name: String = "exported") throws -> URL {
        let copy = sandbox.folder.appendingPathComponent("\(name).fdconv", isDirectory: true)
        try ConversationPackageExport.export(conversationId: place.id, creation: ConvArea.creation(), packagePath: place.path, from: place.area, to: copy)
        return copy
    }

    private static func open(_ copy: URL, in area: any DataArea) throws -> FilesConversationChange.Import {
        guard case let .imported(imported) = try FilesConversationChange.importPackage(copy, into: area) else { throw CocoaError(.fileReadUnknown) }
        return imported
    }

    private static func withPlace(_ label: String, _ body: (Sandbox, C.Place) throws -> Void) throws {
        try C.withICloud(label) { sandbox, place in
            try place.write([
                C.message("a", [C.block(C.one)]), C.message("b", parent: "a", ms: 2, [C.block(C.two)]), C.message("branch", ms: 3, [C.block(C.three)]),
            ], [C.one, C.two, C.three])
            try body(sandbox, place)
        }
    }

    // MARK: Export

    @Test
    func `the exported file is the conversation byte for byte, without the files of deleted messages`() throws {
        try Self.withPlace("export-same") { sandbox, place in
            try place.erase(["a"], at: C.now())
            let before = Sandbox.snapshot(of: place.package)
            let copy = try Self.export(place, to: sandbox)
            #expect(Sandbox.snapshot(of: place.package) == before && place.files.count == 3)
            #expect(Sandbox.snapshot(of: copy) == before.filter { !$0.key.hasSuffix(C.name(C.one)) })
        }
    }

    @Test
    func `a line a crash left torn is not in the exported file, which can be opened, nor are the files of deleted messages`() throws {
        try Self.withPlace("export-torn") { sandbox, place in
            try place.erase(["a"], at: C.now())
            let whole = try Data(contentsOf: place.jsonl)
            try (whole + Data("{\"type\":\"mess\n".utf8)).write(to: place.jsonl)
            try DataAreaFiles.append(ConvArea.user("after", parent: "b", ms: F.creationMs + 9, text: "after the crash"), to: place.jsonl)
            try #require(place.contents().skippedLineNumbers.count == 1)

            let copy = try Self.export(place, to: sandbox)
            #expect(Set(ConversationConflictTests.attachments(copy)) == Set([C.name(C.two), C.name(C.three)]))
            try Sandbox.with("export-torn-other") { other in
                let imported = try Self.open(copy, in: ConvArea.area(other))
                let (here, there) = try (place.contents(), ConvArea.contents(imported.package))
                #expect(there.skippedLineNumbers.isEmpty && there.lines.map(\.id) == here.lines.map(\.id))
            }

            try whole.dropFirst(5).write(to: place.jsonl)
            #expect(throws: FilesChangeError.self) { try Self.export(place, to: sandbox, "without a header") }
        }
    }

    /// What another device wrote at the same time, and a title that waits for the file.
    private static func addPending(to place: C.Place, _ sandbox: Sandbox) throws {
        let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "b", ms: F.creationMs + 9, text: "there"), to: Data(contentsOf: place.jsonl))
        try place.versions.add(ConversationConflictTests.version(sandbox, "1", jsonl: theirs, attachments: [:]), of: place.package)
        try PendingConversationEdits.record(
            PendingConversationEdit(conversationId: place.id, packagePath: place.path, creationMs: F.creationMs, info: ConversationInfo(title: "Later")),
            in: PendingConversationEdits.fileURL(root: place.area.conversationsURL),
        )
    }

    @Test
    func `a title from before the file was here, and what another device wrote at the same time, are in it`() throws {
        try Self.withPlace("export-pending") { sandbox, place in
            try Self.addPending(to: place, sandbox)
            let contents = try ConvArea.contents(Self.export(place, to: sandbox))
            #expect(contents.lines.contains { $0.id == "theirs" })
            #expect(ConvArea.titles(contents) == ["Later"])
        }
    }

    @Test
    func `an export writes nothing into a data area that is read only`() throws {
        try Self.withPlace("export-read-only") { sandbox, place in
            try Self.addPending(to: place, sandbox)
            place.area.access = .readOnly(formatVersion: 99)
            let before = Sandbox.snapshot(of: place.area.rootURL)
            let copy = try Self.export(place, to: sandbox)
            #expect(Sandbox.snapshot(of: copy) == Sandbox.snapshot(of: place.package))
            #expect(Sandbox.snapshot(of: place.area.rootURL) == before)
        }
    }

    @Test
    func `nothing is exported while a file it needs is only in iCloud`() throws {
        try Self.withPlace("export-missing") { sandbox, place in
            try place.erase(["a"], at: C.now())
            for name in [C.one, C.two].map(C.name) { try FileManager.default.removeItem(at: place.attachment(name)) }
            let unused = try F.placeholder(for: place.attachment(C.name(C.one))), needed = try F.placeholder(for: place.attachment(C.name(C.two)))
            #expect(throws: DataAreaError.notDownloaded(path: place.attachment(C.name(C.two)).path)) { try Self.export(place, to: sandbox) }
            #expect(!F.exists(sandbox.folder.appendingPathComponent("exported.fdconv")))

            try FileManager.default.removeItem(at: needed)
            try C.two.write(to: place.attachment(C.name(C.two)))
            let copy = try Self.export(place, to: sandbox)
            #expect(ConversationConflictTests.attachments(copy) == [C.two, C.three].map(C.name).sorted())
            #expect(F.exists(unused))
        }
    }

    @Test
    func `the export waits for the file and then for what it names`() async throws {
        try await Sandbox.withAsync("export-download") { sandbox in
            // iCloud: brings a file that is asked for, except the ones it keeps.
            let cloud = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: Sandbox.tokenA), versions: FakeVersionProvider(),
                download: { url in
                    guard let data = cloud.withLock({ $0[url.lastPathComponent] }) else { return }
                    try data.write(to: url)
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: url.lastPathComponent)))
                },
            )
            sandbox.register(area)
            DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
            let place = C.place(in: area, versions: FakeVersionProvider())
            try place.write([C.message("a", [C.block(C.one)]), C.message("b", ms: 2, [C.block(C.two)])], [C.one, C.two])
            let whole = Sandbox.snapshot(of: place.package)
            for url in [place.jsonl, place.attachment(C.name(C.one))] {
                let data = try Data(contentsOf: url)
                if url == place.jsonl { cloud.withLock { $0[url.lastPathComponent] = data } }
                try FileManager.default.removeItem(at: url)
                try F.placeholder(for: url)
            }
            let progress = DataAreaNotes<[Int]>()
            func download() async throws {
                try await ConversationPackageExport.download(
                    conversationId: place.id, creation: ConvArea.creation(), packagePath: place.path, from: area, limit: Self.limit,
                ) { progress.add([$0, $1]) }
            }
            await #expect(throws: DataAreaError.notDownloaded(path: place.attachment(C.name(C.one)).path)) { try await download() }

            cloud.withLock { $0[C.name(C.one)] = C.one }
            try await download()
            let copy = try Self.export(place, to: sandbox)
            #expect(Sandbox.snapshot(of: copy) == whole)
            #expect(progress.all == [[0, 2], [1, 2], [0, 1]])
        }
    }

    // MARK: Open

    @Test
    func `opening a file of a conversation that is here changes nothing the second time and brings nothing deleted back`() throws {
        try Self.withPlace("import-here") { sandbox, place in
            let copy = try Self.export(place, to: sandbox)
            let before = Sandbox.snapshot(of: place.area.rootURL)
            #expect(try Self.open(copy, in: place.area).conversationId == place.id)
            #expect(Sandbox.snapshot(of: place.area.rootURL) == before)

            try place.erase(["a"], at: C.now())
            try FileManager.default.removeItem(at: place.attachment(C.name(C.one)))
            try place.write([ConvArea.user("new", parent: "b", ms: F.creationMs + 9, text: "since then")])
            let after = Sandbox.snapshot(of: place.area.rootURL)
            #expect(try Self.open(copy, in: place.area).package.path == place.package.path)
            #expect(Sandbox.snapshot(of: place.area.rootURL) == after)
        }
    }

    @Test(arguments: [DataAreaKind.local, .iCloud])
    func `a file from someone else deletes nothing that is still here, and brings back nothing deleted here`(kind: DataAreaKind) throws {
        func check(_ place: C.Place) throws {
            let pictures = ["a", "b", "b before", "c", "d"].map(C.picture), root = place.area.conversationsURL
            let friend = place.area.rootURL.appendingPathComponent("friend.fdconv", isDirectory: true)
            func shown(_ package: URL) throws -> [String] { try ConvArea.contents(package).lines.filter { !$0.isErased }.compactMap(\.id).sorted() }
            try place.write([
                C.message("a", [C.block(pictures[0])]), C.message("b", parent: "a", ms: 2, [C.block(pictures[1])]),
                C.message("b before", parent: "a", ms: 2, [C.block(pictures[2])], versionOf: "b"), C.message("c", parent: "b", ms: 3, [C.block(pictures[3])]),
            ], pictures.dropLast())

            // The friend deletes two, one of them with its earlier version, and writes one below them.
            try FileManager.default.copyItem(at: place.package, to: friend)
            let jsonl = ConversationPackage.jsonlURL(package: friend)
            let deleted = try ConversationMerge.normalize(ConversationErasure.erase(ids: ["a", "b"], rev: C.now(), in: Data(contentsOf: jsonl)))
            try ConversationFileWriter.appending(C.message("d", parent: "c", ms: 4, [C.block(pictures[4])]), to: deleted).write(to: jsonl)
            try pictures[4].write(to: ConversationPackage.attachmentURL(package: friend, fileName: C.name(pictures[4])))
            try #require(shown(friend) == ["c", "d"])

            try place.erase(["c"], at: C.now())
            for time in ["once", "again"] {
                _ = try Self.open(friend, in: place.area)
                #expect(try shown(place.package) == ["a", "b", "b before", "d"], "\(time)")
                try place.index()
                // In iCloud a file goes days later, at the second look.
                for ms in [0, C.hour] { try place.look(at: C.now() + 8 * C.day + ms) }
                #expect(place.files == Set([0, 1, 2, 4].map { C.name(pictures[$0]) }), "\(time)")
            }

            // One that came back under another id is as safe.
            let whole = place.area.rootURL.appendingPathComponent("whole.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: place.package, to: whole)
            try ConversationDeletion.delete(conversationId: place.id, package: place.package, root: root, deletedAt: C.now())
            let back = try Self.open(whole, in: place.area)
            let before = try shown(back.package)
            #expect(try Self.open(friend, in: place.area).package == back.package)
            #expect(try before.count == 4 && shown(back.package) == before)
        }
        switch kind {
        case .iCloud: try C.withICloud("import-friend") { _, place in try check(place) }
        default: try C.withLocal("import-friend", check)
        }
    }

    @Test
    func `a conversation that was deleted comes back as a new one, each time it is deleted again`() throws {
        try Self.withPlace("import-deleted") { sandbox, place in
            let copy = try Self.export(place, to: sandbox)
            let root = place.area.conversationsURL
            var ids = [place.id], package = place.package
            for _ in 0 ..< 2 {
                try ConversationDeletion.delete(conversationId: #require(ids.last), package: package, root: root, deletedAt: C.now())
                let imported = try Self.open(copy, in: place.area)
                #expect(!ids.contains(imported.conversationId))
                #expect(ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: imported.conversationId)) == nil, "nothing deletes it again")
                #expect(FDConvStore.packages(root: root).map(\.lastPathComponent) == [imported.package.lastPathComponent])
                #expect(Set(ConversationConflictTests.attachments(imported.package)) == Set([C.one, C.two, C.three].map(C.name)))
                #expect(try ConvArea.contents(imported.package).lines.count == 3)
                #expect(try Self.open(copy, in: place.area).conversationId == imported.conversationId, "opened twice it is one")
                ids.append(imported.conversationId)
                package = imported.package
            }
        }
    }

    @Test
    func `a conversation opened while everything is being erased is a new one, which stays`() throws {
        try Self.withPlace("import-erasing") { sandbox, place in
            let copy = try Self.export(place, to: sandbox)
            let root = place.area.conversationsURL, erasedAt = C.now()
            let record = EraseRecord.everything(in: place.area, token: nil, erasedAt: erasedAt, listed: [], alsoSmallFiles: [], localModels: [])
            ConversationsBeingErased.set(record, root: root)
            defer { ConversationsBeingErased.set(nil, root: root) }

            let imported = try Self.open(copy, in: place.area)
            for conversation in record.conversations {
                _ = try ConversationDeletion.erase(conversation, erasedAt: erasedAt, root: root, writesMarker: true)
            }
            #expect(FDConvStore.packages(root: root).map(\.lastPathComponent) == [imported.package.lastPathComponent])
            #expect(try ConvArea.contents(imported.package).lines.count == 3)
            #expect(Set(ConversationConflictTests.attachments(imported.package)) == Set([C.one, C.two, C.three].map(C.name)))
            #expect(try Self.open(copy, in: place.area).conversationId == imported.conversationId, "opened again once it is over it is still one")
        }
    }

    @Test
    func `an id in capitals is the same conversation, whichever of the two has it`() throws {
        try Self.withPlace("import-capitals") { sandbox, place in
            let lower = try Self.export(place, to: sandbox, "lower"), upper = try Self.export(place, to: sandbox, "upper")
            let jsonl = try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: upper)), as: UTF8.self)
            try Data(jsonl.replacingOccurrences(of: place.id, with: place.id.uppercased()).utf8).write(to: ConversationPackage.jsonlURL(package: upper))
            let before = Sandbox.snapshot(of: place.area.rootURL)
            #expect(try Self.open(upper, in: place.area).conversationId == place.id)
            #expect(Sandbox.snapshot(of: place.area.rootURL) == before)

            try FileManager.default.removeItem(at: place.package)
            let imported = try Self.open(upper, in: place.area)
            #expect(try ConvArea.contents(imported.package).header?.id == place.id)

            // As 6.0 took one in.
            try FileManager.default.removeItem(at: imported.package)
            try FileManager.default.copyItem(at: upper, to: imported.package)
            #expect(try Self.open(lower, in: place.area).conversationId == place.id)
            #expect(try ConvArea.contents(imported.package).lines.count == 3)
        }
    }

    @Test
    func `a file that is not what its name says is not taken in, and none beside one that is still in iCloud`() throws {
        try Self.withPlace("import-attachments") { sandbox, place in
            let copy = try Self.export(place, to: sandbox)
            try Data("another picture".utf8).write(to: ConversationPackage.attachmentURL(package: copy, fileName: C.name(C.one)))
            for name in [C.one, C.two].map(C.name) { try FileManager.default.removeItem(at: place.attachment(name)) }
            let placeholder = try F.placeholder(for: place.attachment(C.name(C.two)))
            _ = try Self.open(copy, in: place.area)
            let files = try FileManager.default.contentsOfDirectory(atPath: placeholder.deletingLastPathComponent().path)
            #expect(Set(files) == [placeholder.lastPathComponent, C.name(C.three)])

            // The old database is taken in the same way.
            try ConversationPackage.write(jsonl: Data(contentsOf: place.jsonl), attachments: [C.name(C.two): C.two], to: place.package)
            #expect(!F.exists(place.attachment(C.name(C.two))))
        }
    }

    @Test
    func `a file that is damaged, or has a link in it, is refused and nothing is written`() throws {
        try Self.withPlace("import-refused") { sandbox, place in
            let manager = FileManager.default
            let secret = sandbox.folder.appendingPathComponent("secret.txt")
            try Data("secret".utf8).write(to: secret)
            let before = Sandbox.snapshot(of: place.area.rootURL)
            func refuses(_ what: String, _ change: (URL) throws -> Void) throws {
                let copy = try Self.export(place, to: sandbox, what)
                try change(copy)
                #expect(throws: FilesChangeError.self, "\(what)") { try FilesConversationChange.importPackage(copy, into: place.area) }
                #expect(Sandbox.snapshot(of: place.area.rootURL) == before, "\(what)")
            }
            try refuses("no header") { copy in
                let jsonl = ConversationPackage.jsonlURL(package: copy)
                try ConversationFileContents(header: nil, lines: ConvArea.contents(copy).lines).serialized().write(to: jsonl)
            }
            func header(_ change: @escaping (inout [String: ConversationJSON]) -> Void) -> (URL) throws -> Void {
                { copy in
                    let contents = try ConvArea.contents(copy)
                    var fields = try #require(contents.header?.json.objectValue)
                    change(&fields)
                    try ConversationFileContents(header: ConversationLine(json: .object(fields)), lines: contents.lines).serialized()
                        .write(to: ConversationPackage.jsonlURL(package: copy))
                }
            }
            try refuses("no date", header { $0["timestamp"] = .string("yesterday") })
            try refuses("short id", header { $0["id"] = .string("abc") })
            try refuses("long id", header { $0["id"] = .string(String(repeating: "a", count: 300)) })
            try refuses("damaged line") { copy in
                let jsonl = ConversationPackage.jsonlURL(package: copy)
                try (Data(contentsOf: jsonl) + Data("{\"type\":\"mess\n".utf8)).write(to: jsonl)
            }
            try refuses("linked attachment") { try manager.createSymbolicLink(at: ConversationPackage.attachmentURL(package: $0, fileName: "extra.txt"), withDestinationURL: secret) }
            try refuses("linked jsonl") { copy in
                let jsonl = ConversationPackage.jsonlURL(package: copy), real = sandbox.folder.appendingPathComponent("real.jsonl")
                try manager.moveItem(at: jsonl, to: real)
                try manager.createSymbolicLink(at: jsonl, withDestinationURL: real)
            }
            try refuses("linked package") { copy in
                let real = sandbox.folder.appendingPathComponent("real.fdconv", isDirectory: true)
                try manager.moveItem(at: copy, to: real)
                try manager.createSymbolicLink(at: copy, withDestinationURL: real)
            }
        }
    }
}
