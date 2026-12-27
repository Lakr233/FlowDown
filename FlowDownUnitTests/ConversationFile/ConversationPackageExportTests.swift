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

    @Test
    func `the picture of a line that cannot be read is in the exported file and in a duplicate`() throws {
        try Self.withPlace("export-unreadable") { sandbox, place in
            try place.erase(["a"], at: C.now())
            let jsonl = try String(decoding: Data(contentsOf: place.jsonl), as: UTF8.self)
            let lines = jsonl.split(separator: "\n").map { $0.contains(#""id":"b""#) ? String($0.dropLast()) : String($0) }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: place.jsonl)
            try #require(place.contents().skippedLineNumbers.count == 1)

            let expected = Set([C.two, C.three].map(C.name)), root = place.area.conversationsURL, now = ConvArea.creation(F.creationMs + 5000)
            #expect(try Set(ConversationConflictTests.attachments(Self.export(place, to: sandbox))) == expected)
            let made = DataAreaNotes<URL?>(), id = F.newId()
            FDConvStore.duplicate(conversationId: place.id, creation: ConvArea.creation(), root: root, as: id, copyCreation: now) { made.add(try? $0.get()) }
            try ConvArea.drain(id)
            #expect(try Set(ConversationConflictTests.attachments(#require(made.all.first ?? nil))) == expected)
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: root)
            defer { store.close() }
            #expect(try Set(ConversationConflictTests.attachments(store.duplicate(as: F.newId(), creation: now, root: root))) == expected)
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
                C.message("b before", parent: "a", ms: 1, [C.block(pictures[2])], versionOf: "b"), C.message("c", parent: "b", ms: 3, [C.block(pictures[3])]),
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
                let due = C.now() + 8 * C.day
                for ms in [0, C.hour] { try place.look(at: due + ms) }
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

    /// Everything the friend writes has a newer `fd.rev`: between two devices it would win.
    @Test
    func `a file from someone else takes no file and no word from a message that is still here, and completes a stopped reply`() throws {
        let page = Data("<title>Fireworks</title>".utf8), name = ConversationAttachmentFile.fileName(for: page, type: ConversationAttachmentFile.text)
        typealias Edited = ConversationContextReplacement
        func entry(_ id: String, _ parent: String?, _ ms: Int64, _ body: ConversationEntryBody, rev: Int64? = nil) -> ConversationEntry {
            ConversationEntry(
                id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + ms), fd: rev.map { EntryFD(rev: $0) }, body: body,
            )
        }
        let shownFile = BlockFD(kind: "document", file: name, name: "fireworks.html", id: UUID().uuidString)
        func words(_ text: String) -> PIContentBlock { .text(PITextContent(text: text)) }
        func call(_ id: String) -> PIContentBlock { .toolCall(PIToolCallContent(id: id, name: "flowdown_script", arguments: .object(["script": .string(id)]))) }
        func user(_ text: String) -> ConversationEntryBody { .message(.user(PIUserMessage(content: .blocks([words(text)]), timestamp: F.creationMs))) }
        func reply(_ blocks: [PIContentBlock], _ stopReason: String) -> ConversationEntryBody {
            .message(.assistant(PIAssistantMessage(content: blocks, api: "openai-completions", provider: "host", model: "m", stopReason: stopReason, timestamp: F.creationMs)))
        }
        func result(_ call: String, _ blocks: [PIContentBlock]) -> ConversationEntryBody {
            .message(.toolResult(PIToolResultMessage(toolCallId: call, toolName: "Advanced Features", content: blocks, isError: false, timestamp: F.creationMs)))
        }
        try C.withLocal("import-friend-calls") { place in
            try place.write([
                entry("question", nil, 1, user("Fireworks.")),
                entry("reply", "question", 2, reply([words("Here it is."), call("call_1"), call("call_2")], "toolUse")),
                entry("file", "reply", 3, result("call_1", [words("Result: 1"), .text(PITextContent(text: "", fd: shownFile))])),
                entry("other", "file", 4, result("call_2", [words("Result: 2")])),
                entry("answer", "other", 5, reply([words("Tap it.")], "stop")),
                entry("next", "answer", 6, user("More.")),
                entry("stopped", "next", 7, reply([words("Half")], FDConvStore.interruptedStopReason)),
            ])
            try ConversationPackage.write(jsonl: Data(contentsOf: place.jsonl), attachments: [name: page], to: place.package)

            let friend = place.area.rootURL.appendingPathComponent("friend.fdconv", isDirectory: true), jsonl = ConversationPackage.jsonlURL(package: friend)
            try FileManager.default.copyItem(at: place.package, to: friend)
            let rev = C.now()
            var file = ConversationErasure.erase(ids: ["file", "answer"], rev: rev, in: try Data(contentsOf: jsonl), calls: ["reply": ["call_1"]])
            for entry in [
                entry("next", "answer", 6, user("Less."), rev: rev), entry("stopped", "next", 7, reply([words("Half and the rest.")], "stop"), rev: rev),
                entry("without call", "stopped", 8, .contextEdit(targetId: "reply", replacement: Edited(content: .blocks([words("Here it is."), call("call_2")])))),
                entry("hidden", "without call", 9, .contextEdit(targetId: "answer", replacement: nil)),
                entry("last", "hidden", 10, user("Thanks.")),
            ] {
                file = try ConversationMerge.merge([file, ConversationFileWriter.appending(entry, to: F.jsonl(id: place.id, entries: []))]).data
            }
            try file.write(to: jsonl)

            var whole: Data?
            for time in ["once", "again"] {
                _ = try Self.open(friend, in: place.area)
                let rows = try FDConvDisplayRows.rows(
                    of: ConversationTree(data: Data(contentsOf: place.jsonl)), conversationId: place.id, leafId: "last",
                    attachmentData: { try? Data(contentsOf: place.attachment($0)) },
                )
                let shown = rows.messages.filter { $0.role != .toolHint }.map(\.document)
                #expect(shown == ["Fireworks.", "Here it is.", "Tap it.", "More.", "Half and the rest.", "Thanks."], "\(time)")
                let files = rows.attachments["file"]?.map { Data($0.representedDocument.utf8) }, steps = rows.messages.filter { $0.role == .toolHint }.map(\.objectId)
                #expect(files == [page] && steps == ["file", "other"], "\(time)")
                let written = try Data(contentsOf: place.jsonl)
                #expect(written == whole ?? written, "\(time)")
                whole = written
            }
        }
    }

    @Test
    func `a message whose place only the other device knew gets it from the file`() throws {
        try C.withLocal("import-place") { place in
            func file(_ parent: String?, pts: Int64) throws -> Data {
                var second = ConvArea.user("second", parent: parent, ms: F.creationMs + 2, text: "second")
                second.fd = EntryFD(pts: pts)
                return try ConversationFileWriter.appending(second, to: F.jsonl(id: place.id, entries: ["first"]))
            }
            try ConversationPackage.write(jsonl: file(nil, pts: 0), attachments: [:], to: place.package)
            let other = place.area.rootURL.appendingPathComponent("other.fdconv", isDirectory: true)
            try ConversationPackage.write(jsonl: file("first", pts: F.creationMs + 1), attachments: [:], to: other)
            _ = try Self.open(other, in: place.area)
            let parents = try place.contents().lines.map(\.parentId)
            #expect(parents == [nil, "first"])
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
    func `one that cannot be taken in whole leaves nothing here, and takes nothing from the one that is here`() throws {
        try Self.withPlace("import-halfway") { sandbox, place in
            let manager = FileManager.default, root = place.area.conversationsURL
            let copy = try Self.export(place, to: sandbox)
            // It fails after some of it is written, as when the disk is full.
            let last = ConversationPackage.attachmentURL(package: copy, fileName: C.name(C.two))
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: last.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: last.path) }

            try manager.removeItem(at: place.attachment(C.name(C.two)))
            let before = Sandbox.snapshot(of: place.area.rootURL)
            #expect(throws: CocoaError.self) { try Self.open(copy, in: place.area) }
            #expect(Sandbox.snapshot(of: place.area.rootURL) == before)

            let month = place.package.deletingLastPathComponent().deletingLastPathComponent()
            try manager.removeItem(at: month)
            #expect(throws: CocoaError.self) { try Self.open(copy, in: place.area) }
            #expect(!F.exists(month))

            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: last.path)
            #expect(try ConversationConflictTests.attachments(Self.open(copy, in: place.area).package).count == 3)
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

    @Test
    func `export includes files recursively and blocks on undownloaded files including hex-named and nested conversation.jsonl`() throws {
        try Self.withPlace("export-files") { sandbox, place in
            let filesDir = ConversationPackage.filesURL(package: place.package)
            let subDir = filesDir.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let hexName = C.name(Data("unrelated-user-file".utf8))
            let hexUserFile = filesDir.appendingPathComponent(hexName)
            let nestedJsonl = subDir.appendingPathComponent(ConversationFileFormat.jsonlFileName)
            let hexPlaceholder = try F.placeholder(for: hexUserFile)

            // Undownloaded hex-named file in files/ must NEVER be filtered out by AttachmentCleanup.unused!
            #expect(throws: DataAreaError.self) { try Self.export(place, to: sandbox, "blocked-hex") }
            try FileManager.default.removeItem(at: hexPlaceholder)
            try Data("user-hex-content".utf8).write(to: hexUserFile)

            // Undownloaded files/sub/conversation.jsonl must NOT be skipped by DataAreaPackageDownloads.filesNotDownloaded!
            let nestedPlaceholder = try F.placeholder(for: nestedJsonl)
            #expect(throws: DataAreaError.self) { try Self.export(place, to: sandbox, "blocked-nested-jsonl") }
            try FileManager.default.removeItem(at: nestedPlaceholder)
            try Data("nested-user-jsonl".utf8).write(to: nestedJsonl)

            let copy = try Self.export(place, to: sandbox, "complete-with-files")
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: copy).appendingPathComponent(hexName)) == Data("user-hex-content".utf8))
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: copy).appendingPathComponent("sub/conversation.jsonl")) == Data("nested-user-jsonl".utf8))
        }
    }
}
