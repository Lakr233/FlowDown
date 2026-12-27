#if !targetEnvironment(macCatalyst)

    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import os
    @testable import Storage
    import Testing
    import UniformTypeIdentifiers

    /// The folder beside each conversation in Files, which shows what is in it.
    @Suite(.serialized)
    struct ConversationFolderTests {
        typealias F = DataAreaFixtures

        private static let dayMs: Int64 = 1_766_400_000_000
        private static let day = "2025-12/2025-12-22"
        private static let dayId = NSFileProviderItemIdentifier("convdir:\(day)")
        private static let conversations = MappedRootKind.conversations.itemIdentifier

        enum Kind: CaseIterable, Sendable { case copy, local }

        private struct Chat {
            let path: String
            let url: URL
            var package: NSFileProviderItemIdentifier { .init("convpkg:\(path)") }
            var folder: NSFileProviderItemIdentifier { .init("convfold:\(path)") }
            func file(_ name: String) -> NSFileProviderItemIdentifier { .init("convfile:\(path)/\(name)") }
            func userFile(_ subpath: String) -> NSFileProviderItemIdentifier { .init("convuser:\(path)/\(subpath)") }
            var filesURL: URL { ConversationPackage.filesURL(package: url) }
            var jsonl: URL { ConversationPackage.jsonlURL(package: url) }
        }

        private final class Fixture {
            let temporary: URL
            let area: URL
            let config: MappedFileProviderConfig
            let store: MappedFileProviderStore
            let notified = OSAllocatedUnfairLock(initialState: 0)
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_766_400_000))
            private var stores: [MappedFileProviderStore] = []

            init(_ kind: Kind) throws {
                temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ConversationFolder-\(UUID().uuidString)", isDirectory: true)
                let group = temporary.appendingPathComponent("AppGroup", isDirectory: true)
                let shared = SharedFiles.folderURL(containerURL: group)
                let localData = FileProviderBridgeContract.sharedLocalDataURL(containerURL: group)
                area = kind == .copy ? FilesCopy.rootURL(containerURL: group) : localData
                let count = notified, time = clock
                config = MappedFileProviderConfig(
                    sharedFolderURL: shared,
                    mirrorRootURL: SharedFiles.mirrorURL(folderURL: shared),
                    localDataURL: localData,
                    localModelsURL: FileProviderBridgeContract.sharedLocalModelsURL(containerURL: group),
                    bridgeStateURL: FileProviderBridgeContract.stateDirectoryURL(containerURL: group),
                    copyURL: FilesCopy.rootURL(containerURL: group),
                    requests: FilesRequestStore(containerURL: group),
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: { count.withLock { $0 += 1 } },
                    now: { time.withLock { $0 } },
                    localizationProvider: { "en" },
                )
                store = MappedFileProviderStore(config: config)
                stores = [store]
                _ = try SharedFiles.prepareFolder(at: shared)
                for folder in [config.bridgeStateURL, area.appendingPathComponent("Conversations"), area.appendingPathComponent("Models")] {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                if kind == .copy { try FilesCopyState(areaId: "area-1", isComplete: true).write(root: area) }
                let record = ActiveAreaBridgeRecord(
                    kind: kind == .copy ? "icloud" : "local", isDebug: false, iCloudFolderName: "FlowDown", updatedAtMs: ConversationFolderTests.dayMs,
                    areaId: kind == .copy ? "area-1" : nil,
                )
                try JSONEncoder().encode(record).write(to: config.activeAreaFileURL, options: .atomic)
            }

            func cleanup() {
                for store in stores { store.unregisterLocalStateRegistrations() }
                try? FileManager.default.removeItem(at: temporary)
            }

            /// As the extension started again: nothing is remembered.
            func freshStore() -> MappedFileProviderStore {
                let fresh = MappedFileProviderStore(config: config)
                stores.append(fresh)
                return fresh
            }

            @discardableResult
            func add(_ number: Int = 1, title: String, records: [ConversationEntry] = [], attachments: [String: Data] = [:]) throws -> Chat {
                let root = area.appendingPathComponent("Conversations", isDirectory: true)
                let id = String(format: "%08x-1111-4111-8111-111111111111", number), ms = ConversationFolderTests.dayMs + Int64(number) * 1000
                var data = try F.jsonl(id: id, entries: [title], creationMs: ms)
                for record in records { data = try ConversationFileWriter.appending(record, to: data) }
                let url = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: ms)
                try ConversationPackage.write(jsonl: data, attachments: attachments, to: url)
                return try Chat(path: #require(FDConvStore.relativePath(ofPackage: url, root: root)), url: url)
            }

            /// With the title known, a list needs nothing of what is in the conversation. Reading it all the same is an error.
            func makeUnreadable(_ chat: Chat, title: String) throws {
                let ms = ConversationFolderTests.dayMs
                let entry = TitleBridgeEntry(id: F.newId(), title: title, creationMs: ms, modifiedMs: ms)
                try JSONEncoder().encode(TitleBridgeFile(updatedAtMs: ms, entries: [chat.path: entry])).write(to: config.titlesFileURL)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: chat.jsonl.path)
            }

            func names(_ folder: NSFileProviderItemIdentifier) throws -> [String] { try store.children(of: folder).map(\.name) }

            /// What Files gets when the item is opened.
            func open(_ id: NSFileProviderItemIdentifier) throws -> URL {
                let url = try #require(store.urlForItem(withPersistentIdentifier: id))
                try store.startProvidingItem(at: url)
                return url
            }
        }

        // MARK: Records

        private static func picture(_ file: String, _ name: String?, preview: String? = nil) -> PIContentBlock {
            .image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(file: file, preview: preview, name: name, bytes: 7)))
        }

        private static func document(_ file: String, _ name: String?) -> PIContentBlock {
            .text(PITextContent(text: "", fd: BlockFD(kind: "document", file: file, name: name)))
        }

        private static func message(_ id: String, _ blocks: [PIContentBlock], ms: Int64 = dayMs + 5000) -> ConversationEntry {
            ConversationEntry(
                id: id, parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: ms),
                body: .message(.user(PIUserMessage(content: .blocks(blocks), timestamp: ms))),
            )
        }

        private static func toolResult(_ id: String, _ blocks: [PIContentBlock], ms: Int64 = dayMs + 6000) -> ConversationEntry {
            ConversationEntry(
                id: id, parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: ms),
                body: .message(.toolResult(PIToolResultMessage(toolCallId: "call", toolName: "script", content: blocks, isError: false, timestamp: ms))),
            )
        }

        private static func expectProtected(_ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ work: () throws -> some Any) {
            let error = #expect(throws: MappedFileProviderError.self, what, sourceLocation: sourceLocation) { _ = try work() }
            guard case .protectedItem? = error else {
                Issue.record("\(what): \(String(describing: error))", sourceLocation: sourceLocation)
                return
            }
        }

        // MARK: Two Items For Each

        @Test(arguments: Kind.allCases)
        func `each conversation has its file and a folder of the same name`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Fireworks")
            try f.makeUnreadable(chat, title: "Fireworks")

            let rows = try f.store.children(of: Self.dayId)
            #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.itemIdentifier, $0.name) }) == [chat.package: "Fireworks.fdconv", chat.folder: "Fireworks"])
            #expect(try f.store.entry(for: Self.dayId).childCount == rows.count)
            let folder = try f.store.entry(for: chat.folder)
            #expect(folder.isDirectory && folder.typeIdentifier == UTType.folder.identifier && folder.childCount == nil)
            #expect(folder.capabilities == [.allowsContentEnumerating, .allowsAddingSubItems] && folder.parentItemIdentifier == Self.dayId)
            #expect(try f.store.isContainer(chat.folder) && !f.store.isContainer(chat.package))
            // It cannot be read, which is not the same as empty.
            #expect(throws: MappedFileProviderError.self) { try f.store.children(of: chat.folder) }
        }

        @Test
        func `the names are those of the conversation whatever its title is`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let slash = try f.add(1, title: "This/That: \u{0007}?"), long = try f.add(2, title: String(repeating: "长标题🎆", count: 60))
            let same = try [3, 4].map { try f.add($0, title: "Same") }
            let plain = try f.add(5, title: "Notes"), package = try f.add(6, title: "Notes.fdconv")
            let names = try Dictionary(uniqueKeysWithValues: f.store.children(of: Self.dayId).map { ($0.itemIdentifier, $0.name) })
            #expect(names.count == 12 && Set(names.values.map { $0.lowercased() }).count == 12)
            for chat in [slash, long, plain] + same {
                let file = try #require(names[chat.package]), folder = try #require(names[chat.folder])
                #expect(file == folder + ".fdconv")
                #expect(!folder.contains("/") && file.utf8.count <= 120)
            }
            #expect(names[package.package] == "Notes.fdconv.fdconv" && names[package.folder] == "Notes.fdconv 2")
            // The address says the name the list says.
            for (id, name) in names { #expect(f.store.urlForItem(withPersistentIdentifier: id)?.lastPathComponent == name) }
        }

        @Test(arguments: Kind.allCases)
        func `search and recents have each conversation once and read none`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Once", records: [Self.message("m", [Self.document("a.txt", "a.txt")])], attachments: ["a.txt": Data("a".utf8)])
            try f.makeUnreadable(chat, title: "Once")
            let found = f.store.workingSet()
            #expect(found.entries.map(\.identifier).filter { $0.contains(chat.path) } == [chat.package.rawValue])
            #expect(found.unlisted.isEmpty)
        }

        // MARK: What Is In It

        @Test(arguments: Kind.allCases)
        func `the folder has the file and what the messages hold under their own names`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let bytes = Dictionary(uniqueKeysWithValues: [
                "p1.png", "p2.png", "p3.jpg", "p4.png", "page.txt", "pdf.txt", "note.txt", "clip.m4a", "preview.png", "draft.png", "gone.png", "shared.txt",
            ].map { ($0, Data("bytes of \($0)".utf8)) })
            let made = Self.dayMs + 5000
            var records = [
                Self.message("m1", [Self.picture("p1.png", "photo.png", preview: "preview.png"), Self.picture("p2.png", "Photo.png"), Self.picture("p3.jpg", "IMG_1.HEIC")]),
                Self.message("m2", [Self.picture("p4.png", "Generated Image"), Self.document("pdf.txt", "report.pdf"), Self.document("note.txt", "Pasted: a/b")]),
                Self.toolResult("t1", [Self.document("page.txt", "page.html"), Self.document("shared.txt", "same.csv")]),
                Self.message("m3", [Self.document("shared.txt", "same.csv"), .text(PITextContent(text: "", fd: BlockFD(kind: "audio", file: "clip.m4a", name: "Audio Clip.m4a")))]),
                Self.message("m4", [Self.picture("gone.png", "gone.png"), Self.document("shared.txt", "same.csv")]),
                // As a file from elsewhere could say.
                Self.message("m5", [Self.document("../conversation.jsonl", "outside.txt"), Self.document(".hidden", "hidden.txt")]),
            ]
            records.append(ConversationEntry(id: "text", parentId: nil, timestamp: records[0].timestamp, body: .message(.user(PIUserMessage(content: .text("the word \"file\" alone"), timestamp: made)))))
            let chat = try f.add(title: "Things", records: records, attachments: bytes)
            try ConversationErasure.erase(ids: ["m4"], rev: made + 1, in: Data(contentsOf: chat.jsonl)).write(to: chat.jsonl)

            let date = ConversationAttachmentFile.dateFileName(date: Date(timeIntervalSince1970: TimeInterval(made) / 1000), pathExtension: "png")
            let expected = [
                "conversation.jsonl": nil, "photo.png": "p1.png", "Photo 2.png": "p2.png", "IMG_1.jpg": "p3.jpg", date: "p4.png", "report.pdf.txt": "pdf.txt",
                "Pasted- a-b.txt": "note.txt", "page.html": "page.txt", "same.csv": "shared.txt", "Audio Clip.m4a": "clip.m4a",
            ]
            let rows = try f.store.children(of: chat.folder)
            #expect(rows.count == expected.count && Set(rows.map(\.name)) == Set(expected.keys))
            for row in rows {
                #expect(row.parentItemIdentifier == chat.folder && row.capabilities == .allowsReading && !row.isDirectory)
                #expect(try f.store.entry(for: row.itemIdentifier) == row)
                let source = try expected[row.name].flatMap(\.self).map { try #require(bytes[$0]) } ?? Data(contentsOf: chat.jsonl)
                #expect(try Data(contentsOf: f.open(row.itemIdentifier)) == source, "\(row.name)")
                #expect(row.size == source.count, "\(row.name)")
                #expect(row.isDownloaded == (kind == .copy ? true : nil))
            }
            let types = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0.typeIdentifier) })
            #expect(types["conversation.jsonl"] == UTType.plainText.identifier && types["report.pdf.txt"] == UTType.plainText.identifier)
            #expect(types["page.html"] == UTType.html.identifier && types["photo.png"] == UTType.png.identifier)

            // The whole folder, copied out: the same files, flat.
            let whole = try f.open(chat.folder)
            #expect(whole.lastPathComponent == "Things")
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: whole.path)) == Set(expected.keys))
            #expect(try Data(contentsOf: whole.appendingPathComponent("page.html")) == bytes["page.txt"])
        }

        @Test
        func `what comes and goes in a conversation is told while its folder is open`() throws {
            let f = try Fixture(.local)
            defer { f.cleanup() }
            let chat = try f.add(title: "Open", records: [Self.message("m1", [Self.document("a.txt", "a.md")])], attachments: ["a.txt": Data("a".utf8), "b.txt": Data("b".utf8)])
            let enumerator = FileProviderEnumerator(scope: .container(chat.folder), store: f.store, snapshotStore: MappedFilesSnapshotStore())
            let anchor = OSAllocatedUnfairLock<NSFileProviderSyncAnchor?>(uncheckedState: nil)
            enumerator.currentSyncAnchor { value in anchor.withLockUnchecked { $0 = value } }
            _ = try f.open(chat.folder)

            try ConversationFileWriter.append(Self.message("m2", [Self.document("b.txt", "b.md")]), toFileAt: chat.jsonl)
            let first = Changes()
            try enumerator.enumerateChanges(for: first, from: #require(anchor.withLockUnchecked { $0 }))
            #expect(Set(first.updated) == ["b.md", "conversation.jsonl"] && first.deleted.isEmpty)
            #expect(try FileManager.default.fileExists(atPath: f.open(chat.folder).appendingPathComponent("b.md").path))

            try ConversationErasure.erase(ids: ["m1"], rev: Self.dayMs + 9000, in: Data(contentsOf: chat.jsonl)).write(to: chat.jsonl)
            let second = Changes()
            try enumerator.enumerateChanges(for: second, from: #require(first.anchor))
            #expect(second.updated == ["conversation.jsonl"] && second.deleted == [chat.file("a.md").rawValue])
            #expect(try !FileManager.default.fileExists(atPath: f.open(chat.folder).appendingPathComponent("a.md").path))
        }

        private final class Changes: NSObject, NSFileProviderChangeObserver {
            var updated: [String] = []
            var deleted: [String] = []
            var anchor: NSFileProviderSyncAnchor?
            func didUpdate(_ items: [NSFileProviderItem]) { updated += items.map(\.filename) }
            func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { deleted += identifiers.map(\.rawValue) }
            func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing _: Bool) { self.anchor = anchor }
            func finishEnumeratingWithError(_ error: any Error) { Issue.record(error) }
        }

        // MARK: Virtual Items Stay Protected While User Files Are Writable

        @Test(arguments: Kind.allCases)
        func `virtual files and the folder itself stay protected while user files can be added`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Safe", records: [Self.message("m", [Self.document("a.txt", "a.md")])], attachments: ["a.txt": Data("original".utf8)])
            let before = try ConversationPackage.read(package: chat.url)
            for id in [chat.folder, chat.file("a.md"), chat.file("conversation.jsonl")] {
                Self.expectProtected("rename \(id.rawValue)") { try f.store.renameItem(withIdentifier: id, toName: "New") }
                Self.expectProtected("delete \(id.rawValue)") { try f.store.deleteItem(withIdentifier: id) }
                Self.expectProtected("trash \(id.rawValue)") { try f.store.trashItem(withIdentifier: id) }
                Self.expectProtected("move \(id.rawValue)") { try f.store.reparentItem(withIdentifier: id, toParentItemWithIdentifier: .rootContainer, newName: nil) }
            }

            // An app that writes into virtual items all the same.
            for name in ["a.md", "conversation.jsonl"] {
                let given = try f.open(chat.file(name))
                let original = try Data(contentsOf: given)
                #expect(f.store.saveChange(at: given).isEmpty && f.store.children(of: chat.folder, named: name)?.unsavedReason == nil)
                try Data("written by another app".utf8).write(to: given)
                #expect(Set(f.store.saveChange(at: given)) == [chat.folder, chat.file(name)])
                #expect(f.store.children(of: chat.folder, named: name)?.unsavedReason != nil)
                #expect(try Data(contentsOf: f.open(chat.file(name))) == original)
            }
            let inside = try f.open(chat.folder).appendingPathComponent("a.md")
            try Data("written into the folder".utf8).write(to: inside)
            _ = f.store.saveChange(at: inside)
            #expect(try Data(contentsOf: f.open(chat.folder).appendingPathComponent("a.md")) == Data("original".utf8))

            let kept = f.config.bridgeStateURL.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName)
            #expect(try FileManager.default.contentsOfDirectory(atPath: kept.path).count == 3)
            let after = try ConversationPackage.read(package: chat.url)
            #expect(after.jsonl == before.jsonl && after.attachments == before.attachments && f.config.requests.all().isEmpty)

            // Cannot shadow conversation.jsonl or virtual attachment names at the top level.
            let jsonlSpoof = f.temporary.appendingPathComponent("CONVERSATION.JSONL")
            try Data("spoof".utf8).write(to: jsonlSpoof)
            Self.expectProtected("import conversation.jsonl") { try f.store.importDocument(at: jsonlSpoof, toParentItemIdentifier: chat.folder) }
            Self.expectProtected("mkdir conversation.jsonl") { try f.store.createDirectory(withName: "conversation.jsonl", inParentItemIdentifier: chat.folder) }

            let attSpoof = f.temporary.appendingPathComponent("A.MD")
            try Data("spoof".utf8).write(to: attSpoof)
            Self.expectProtected("import colliding with virtual attachment") { try f.store.importDocument(at: attSpoof, toParentItemIdentifier: chat.folder) }
            Self.expectProtected("mkdir colliding with virtual attachment") { try f.store.createDirectory(withName: "a.md", inParentItemIdentifier: chat.folder) }

            // Hidden and invalid names are rejected.
            for badName in [".hidden", "..", "a/b", "bad\u{0007}name"] {
                #expect(throws: SharedFilesError.self) {
                    _ = try f.store.createDirectory(withName: badName, inParentItemIdentifier: chat.folder)
                }
            }
        }

        @Test(arguments: Kind.allCases)
        func `writable conversation folder supports full CRUD, nested folders, reparenting, and materialize`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(1, title: "Workspace", records: [Self.message("m", [Self.document("a.txt", "a.md")])], attachments: ["a.txt": Data("att".utf8)])
            let otherChat = try f.add(2, title: "Other")

            // 1. Import a file into the conversation folder.
            let srcFile = f.temporary.appendingPathComponent("report.csv")
            try Data("col1,col2\n1,2\n".utf8).write(to: srcFile)
            let imported = try f.store.importDocument(at: srcFile, toParentItemIdentifier: chat.folder).entry
            #expect(imported.itemIdentifier == chat.userFile("report.csv"))
            #expect(imported.parentItemIdentifier == chat.folder)
            #expect(!imported.isDirectory)
            #expect(imported.capabilities == [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting])
            #expect(try Data(contentsOf: chat.filesURL.appendingPathComponent("report.csv")) == Data("col1,col2\n1,2\n".utf8))

            // Collision on duplicate import throws SharedFilesError.collision(existing: convuser:...).
            let collision = #expect(throws: SharedFilesError.self) {
                _ = try f.store.importDocument(at: srcFile, toParentItemIdentifier: chat.folder)
            }
            #expect(collision == .collision(existing: chat.userFile("report.csv").rawValue))

            // 2. Create nested subdirectories and import a folder tree + nested conversation.jsonl (allowed inside subdir!).
            let docsDir = try f.store.createDirectory(withName: "Docs", inParentItemIdentifier: chat.folder).entry
            #expect(docsDir.itemIdentifier == chat.userFile("Docs"))
            #expect(docsDir.isDirectory && docsDir.capabilities == [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting])
            let subDir = try f.store.createDirectory(withName: "Sub", inParentItemIdentifier: docsDir.itemIdentifier).entry
            #expect(subDir.itemIdentifier == chat.userFile("Docs/Sub"))

            let nestedJsonl = f.temporary.appendingPathComponent("conversation.jsonl")
            try Data("user nested jsonl".utf8).write(to: nestedJsonl)
            let nestedEntry = try f.store.importDocument(at: nestedJsonl, toParentItemIdentifier: subDir.itemIdentifier).entry
            #expect(nestedEntry.itemIdentifier == chat.userFile("Docs/Sub/conversation.jsonl"))

            let importDir = f.temporary.appendingPathComponent("BundleDir", isDirectory: true)
            try FileManager.default.createDirectory(at: importDir.appendingPathComponent("Inner", isDirectory: true), withIntermediateDirectories: true)
            try Data("inner-bytes".utf8).write(to: importDir.appendingPathComponent("Inner/data.bin"))
            let importedDir = try f.store.importDocument(at: importDir, toParentItemIdentifier: chat.folder).entry
            #expect(importedDir.itemIdentifier == chat.userFile("BundleDir") && importedDir.isDirectory)
            #expect(try Data(contentsOf: chat.filesURL.appendingPathComponent("BundleDir/Inner/data.bin")) == Data("inner-bytes".utf8))

            // 3. Edit in place (open mirror -> modify -> saveChange).
            let mirrorFile = try f.open(chat.userFile("report.csv"))
            try Data("col1,col2\n3,4\n".utf8).write(to: mirrorFile)
            let changedContainers = f.store.saveChange(at: mirrorFile)
            #expect(changedContainers.contains(chat.folder))
            #expect(try Data(contentsOf: chat.filesURL.appendingPathComponent("report.csv")) == Data("col1,col2\n3,4\n".utf8))

            // 4. Case-only rename & regular rename.
            let caseRenamed = try f.store.renameItem(withIdentifier: chat.userFile("report.csv"), toName: "Report.CSV").entry
            #expect(caseRenamed.itemIdentifier == chat.userFile("Report.CSV"))
            let renamed = try f.store.renameItem(withIdentifier: chat.userFile("Report.CSV"), toName: "summary.csv").entry
            #expect(renamed.itemIdentifier == chat.userFile("summary.csv"))

            // Cannot rename to conversation.jsonl or virtual attachment at top level.
            Self.expectProtected("rename to conversation.jsonl") {
                try f.store.renameItem(withIdentifier: chat.userFile("summary.csv"), toName: "conversation.jsonl")
            }
            Self.expectProtected("rename to virtual attachment") {
                try f.store.renameItem(withIdentifier: chat.userFile("summary.csv"), toName: "a.md")
            }

            // 5. Reparent within conversation folder, cannot move dir into itself/descendant.
            let movedIn = try f.store.reparentItem(
                withIdentifier: chat.userFile("summary.csv"),
                toParentItemWithIdentifier: docsDir.itemIdentifier,
                newName: "moved.csv",
            ).entry
            #expect(movedIn.itemIdentifier == chat.userFile("Docs/moved.csv"))
            #expect(throws: SharedFilesError.self) {
                _ = try f.store.reparentItem(
                    withIdentifier: docsDir.itemIdentifier,
                    toParentItemWithIdentifier: subDir.itemIdentifier,
                    newName: nil,
                )
            }

            // 6. Reparent from shared root (.local) into conversation folder, and back out to shared root.
            let localSrc = f.temporary.appendingPathComponent("shared-note.txt")
            try Data("from-shared".utf8).write(to: localSrc)
            let localEntry = try f.store.importDocument(at: localSrc, toParentItemIdentifier: .rootContainer).entry
            let movedIntoConv = try f.store.reparentItem(
                withIdentifier: localEntry.itemIdentifier,
                toParentItemWithIdentifier: chat.folder,
                newName: nil,
            ).entry
            #expect(movedIntoConv.itemIdentifier == chat.userFile("shared-note.txt"))
            #expect(throws: SharedFilesError.self) { _ = try f.store.entry(for: localEntry.itemIdentifier) }

            let movedBackToLocal = try f.store.reparentItem(
                withIdentifier: movedIntoConv.itemIdentifier,
                toParentItemWithIdentifier: .rootContainer,
                newName: "returned-note.txt",
            ).entry
            #expect(movedBackToLocal.itemIdentifier == NSFileProviderItemIdentifier("/returned-note.txt"))
            #expect(throws: SharedFilesError.self) { _ = try f.store.entry(for: chat.userFile("shared-note.txt")) }

            // 7. Reparent across two conversations.
            let movedAcross = try f.store.reparentItem(
                withIdentifier: chat.userFile("Docs/moved.csv"),
                toParentItemWithIdentifier: otherChat.folder,
                newName: "transferred.csv",
            ).entry
            #expect(movedAcross.itemIdentifier == otherChat.userFile("transferred.csv"))
            #expect(try Data(contentsOf: otherChat.filesURL.appendingPathComponent("transferred.csv")) == Data("col1,col2\n3,4\n".utf8))
            #expect(!F.exists(chat.filesURL.appendingPathComponent("Docs/moved.csv")))

            // 8. Materialize whole conversation folder includes recursive files/.
            let wholeFolder = try f.open(chat.folder)
            #expect(F.exists(wholeFolder.appendingPathComponent("conversation.jsonl")))
            #expect(F.exists(wholeFolder.appendingPathComponent("a.md")))
            #expect(try Data(contentsOf: wholeFolder.appendingPathComponent("Docs/Sub/conversation.jsonl")) == Data("user nested jsonl".utf8))
            #expect(try Data(contentsOf: wholeFolder.appendingPathComponent("BundleDir/Inner/data.bin")) == Data("inner-bytes".utf8))

            // 9. Delete and trash user files/directories.
            _ = try f.store.deleteItem(withIdentifier: chat.userFile("BundleDir"))
            #expect(!F.exists(chat.filesURL.appendingPathComponent("BundleDir")))
            _ = try f.store.trashItem(withIdentifier: chat.userFile("Docs"))
            #expect(!F.exists(chat.filesURL.appendingPathComponent("Docs")))

            if kind == .copy {
                // Verify iCloud mode recorded requests for mutations (and none marked isDelete!).
                let requests = f.config.requests.all()
                #expect(!requests.isEmpty)
                #expect(requests.allSatisfy { $0.action.isConversationFile && !$0.action.isDelete })
            }
        }

        @Test(arguments: Kind.allCases)
        func `large attachment with conversationFile is deduplicated and real files disambiguate virtual names`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let bigBlock = PIContentBlock.text(PITextContent(
                text: "",
                fd: BlockFD(
                    kind: "document",
                    file: "excerpt.txt",
                    name: "big.log",
                    bytes: 200_000,
                    conversationFile: "big.log",
                    truncated: true,
                    totalLines: 5000,
                    totalCharacters: 200_000,
                ),
            ))
            let normalBlock = Self.document("normal.txt", "notes.txt")
            let chat = try f.add(
                title: "Dedup",
                records: [Self.message("m1", [bigBlock, normalBlock])],
                attachments: ["excerpt.txt": Data("head...tail".utf8), "normal.txt": Data("virtual-note".utf8)],
            )
            try FileManager.default.createDirectory(at: chat.filesURL, withIntermediateDirectories: true)
            try Data("full-big-log".utf8).write(to: chat.filesURL.appendingPathComponent("big.log"))
            try Data("user-real-note".utf8).write(to: chat.filesURL.appendingPathComponent("notes.txt"))

            let rows = try f.store.children(of: chat.folder)
            let byName = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0) })
            // big.log appears ONLY ONCE as a writable convuser item, never duplicated as convfile.
            #expect(rows.count { $0.name.lowercased().hasPrefix("big") } == 1)
            #expect(byName["big.log"]?.itemIdentifier == chat.userFile("big.log"))
            #expect(byName["big.log"]?.capabilities.contains(.allowsWriting) == true)

            // Real files/notes.txt reserves "notes.txt" so the virtual attachment disambiguates to "notes 2.txt".
            #expect(byName["notes.txt"]?.itemIdentifier == chat.userFile("notes.txt"))
            #expect(byName["notes 2.txt"]?.itemIdentifier == chat.file("notes 2.txt"))
            #expect(byName["notes 2.txt"]?.capabilities == .allowsReading)
        }

        @Test
        func `undownloaded conversation package or user file refuses mutation and materialization`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let chat = try f.add(title: "Cloud")
            let whole = f.temporary.appendingPathComponent("cloud-whole.fdconv")
            try FileManager.default.moveItem(at: chat.url, to: whole)
            let pkgPlaceholder = FilesCopy.placeholderURL(for: chat.url)
            try Data().write(to: pkgPlaceholder)

            let sample = f.temporary.appendingPathComponent("sample.txt")
            try Data("hi".utf8).write(to: sample)
            Self.expectAway { try f.store.importDocument(at: sample, toParentItemIdentifier: chat.folder) }
            Self.expectAway { try f.store.createDirectory(withName: "Sub", inParentItemIdentifier: chat.folder) }
            #expect(f.config.requests.all().isEmpty)

            // Restore package, add an undownloaded placeholder inside files/.
            try FileManager.default.moveItem(at: whole, to: chat.url)
            try FileManager.default.removeItem(at: pkgPlaceholder)
            try FileManager.default.createDirectory(at: chat.filesURL, withIntermediateDirectories: true)
            let remoteFile = chat.filesURL.appendingPathComponent("huge.pdf")
            try Data().write(to: FilesCopy.placeholderURL(for: remoteFile))

            let rows = try Dictionary(uniqueKeysWithValues: f.store.children(of: chat.folder).map { ($0.name, $0) })
            #expect(rows["huge.pdf"]?.itemIdentifier == chat.userFile("huge.pdf"))
            #expect(rows["huge.pdf"]?.isDownloaded == false)
            Self.expectAway { try f.open(chat.userFile("huge.pdf")) }
            Self.expectAway { try f.open(chat.folder) }
        }

        /// Its pictures and files have other names than in the `.fdconv`, and none of them would be found.
        @Test(arguments: Kind.allCases)
        func `a folder copied out is not taken for the conversation when it is put back`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let bytes = Data("a".utf8), name = ConversationAttachmentFile.fileName(for: bytes, type: ConversationAttachmentFile.text)
            let chat = try f.add(title: "Trip", records: [Self.message("m", [Self.document(name, "a.md")])], attachments: [name: bytes])
            let out = f.temporary.appendingPathComponent("Out", isDirectory: true)
            func copy(_ id: NSFileProviderItemIdentifier, as name: String) throws -> URL {
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                let copy = out.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.copyItem(at: f.open(id), to: copy)
                return copy
            }
            let folders = try [copy(chat.folder, as: "Trip"), copy(chat.folder, as: "Trip.fdconv")], package = try copy(chat.package, as: "Whole.fdconv")
            _ = try f.store.deleteItem(withIdentifier: chat.package)
            let requests = f.config.requests.all().count
            for folder in folders {
                for parent in [Self.conversations, Self.dayId] {
                    let error = #expect(throws: MappedFileProviderError.self, "\(folder.lastPathComponent)") { try f.store.importDocument(at: folder, toParentItemIdentifier: parent) }
                    guard case .invalidDocument? = error else {
                        Issue.record("\(String(describing: error))")
                        continue
                    }
                }
                #expect(F.exists(folder.appendingPathComponent("a.md")))
            }
            #expect(f.config.requests.all().count == requests && f.store.workingSet().entries.allSatisfy { !$0.name.hasPrefix("Trip") })

            let back = try f.store.importDocument(at: package, toParentItemIdentifier: Self.conversations).entry
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: f.open(back.itemIdentifier), fileName: name)) == bytes)
        }

        @Test(arguments: Kind.allCases)
        func `a rename and a delete of the file change both`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Old", records: [Self.message("m", [Self.document("a.txt", "a.md")])], attachments: ["a.txt": Data("a".utf8)])
            let old = try f.open(chat.folder), file = try f.open(chat.file("a.md"))

            _ = try f.store.renameItem(withIdentifier: chat.package, toName: "New.fdconv")
            #expect(try Set(f.names(Self.dayId)) == ["New.fdconv", "New"])
            let new = try f.open(chat.folder)
            #expect(new.lastPathComponent == "New" && F.exists(new.appendingPathComponent("a.md")) && !F.exists(old))
            // What another app has open stays where it is.
            #expect(try f.open(chat.file("a.md")) == file)

            // What could not be saved is told only as long as it is there.
            let unsaved = FilesUnsavedStore(stateFolder: f.config.bridgeStateURL)
            try Data("written by another app".utf8).write(to: file)
            _ = f.store.saveChange(at: file)
            try #require(Set(unsaved.all(nowMs: Self.dayMs).keys) == [chat.file("a.md").rawValue])
            try unsaved.set(FilesUnsavedReason(kind: .failed, domain: "", code: 0, atMs: Self.dayMs), for: "convfile:\(chat.path)2/a.md")

            _ = try f.store.deleteItem(withIdentifier: chat.package)
            #expect(try f.names(Self.dayId).isEmpty)
            #expect(Set(unsaved.all(nowMs: Self.dayMs).keys) == ["convfile:\(chat.path)2/a.md"])
            #expect(throws: SharedFilesError.self) { try f.store.children(of: chat.folder) }
            #expect(throws: SharedFilesError.self) { try f.store.entry(for: chat.file("a.md")) }
            #expect(!F.exists(new) && !F.exists(file))
        }

        // MARK: Not Downloaded

        @Test
        func `a conversation still in iCloud is shown twice and says so when its folder is opened`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let chat = try f.add(title: "Away", records: [Self.message("m", [Self.document("a.txt", "a.md"), Self.picture("p.png", "p.png")])], attachments: ["a.txt": Data("a".utf8), "p.png": Data("picture".utf8)])
            let whole = f.temporary.appendingPathComponent("whole.fdconv")
            try FileManager.default.moveItem(at: chat.url, to: whole)
            let placeholder = FilesCopy.placeholderURL(for: chat.url)
            try Data().write(to: placeholder)
            let rows = try f.store.children(of: Self.dayId)
            #expect(Set(rows.map(\.itemIdentifier)) == [chat.package, chat.folder])
            #expect(try f.store.entry(for: Self.dayId).childCount == 2 && f.store.isContainer(chat.folder))
            #expect(f.notified.withLock { $0 } == 0)
            Self.expectAway { try f.store.children(of: chat.folder) }
            #expect(f.notified.withLock { $0 } == 1)

            // It is here, one picture of it not.
            try FileManager.default.moveItem(at: whole, to: chat.url)
            try FileManager.default.removeItem(at: placeholder)
            let picture = ConversationPackage.attachmentURL(package: chat.url, fileName: "p.png")
            try FileManager.default.removeItem(at: picture)
            try Data().write(to: FilesCopy.placeholderURL(for: picture))
            let files = try Dictionary(uniqueKeysWithValues: f.store.children(of: chat.folder).map { ($0.name, $0) })
            #expect(files.count == 3 && files["a.md"]?.isDownloaded == true && files["p.png"]?.isDownloaded == false && files["p.png"]?.size == 7)
            _ = try f.open(chat.file("a.md"))
            Self.expectAway { try f.open(chat.file("p.png")) }
            // Never a part that looks like everything.
            Self.expectAway { try f.open(chat.folder) }
        }

        private static func expectAway(sourceLocation: SourceLocation = #_sourceLocation, _ work: () throws -> some Any) {
            let error = #expect(throws: MappedFileProviderError.self, sourceLocation: sourceLocation) { _ = try work() }
            guard case .serverUnreachable? = error else {
                Issue.record("\(String(describing: error))", sourceLocation: sourceLocation)
                return
            }
        }

        // MARK: Addresses

        @Test(arguments: Kind.allCases)
        func `an address leads back to its item also after the extension started again`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Café", records: [Self.message("m", [Self.document("a.txt", "Résumé.md")])], attachments: ["a.txt": Data("a".utf8)])
            for id in [chat.package, chat.folder, chat.file("Résumé.md"), chat.file("conversation.jsonl")] {
                #expect(try f.store.entry(for: id).itemIdentifier == id)
                let url = try #require(f.store.urlForItem(withPersistentIdentifier: id))
                #expect(f.store.persistentIdentifierForItem(at: url) == id)
                #expect(f.freshStore().persistentIdentifierForItem(at: url) == id, "nothing written down")
                try f.store.preparePlaceholderDirectory(at: url, identifier: id)
                #expect(f.freshStore().persistentIdentifierForItem(at: url) == id)
                try f.freshStore().startProvidingItem(at: url)
                #expect(F.exists(url))
                f.store.stopProvidingItem(at: url)
                #expect(!F.exists(url))
            }
            #expect(F.exists(chat.jsonl))
        }

        /// Files looks at the address of a tapped conversation to find the app for it, before it asks for what is in it.
        @Test(arguments: Kind.allCases)
        func `a conversation has a place at its address before it is read, and is whole when it is`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "Tapped")
            let url = try #require(f.store.urlForItem(withPersistentIdentifier: chat.package))
            func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path) }
            for _ in 0 ..< 2 {
                f.store.holdPlace(of: chat.package, at: url)
                #expect(try names().isEmpty)
                #expect(f.freshStore().persistentIdentifierForItem(at: url) == chat.package)
                _ = try f.open(chat.package)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: url)) == Data(contentsOf: chat.jsonl))
                // What is there stays.
                f.store.holdPlace(of: chat.package, at: url)
                #expect(try !names().isEmpty)
                f.store.stopProvidingItem(at: url)
            }
            // Also when something else took it away, which does not know what is written down beside it.
            _ = try f.open(chat.package)
            try FileManager.default.removeItem(at: url)
            f.store.holdPlace(of: chat.package, at: url)
            _ = try f.open(chat.package)
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: url)) == Data(contentsOf: chat.jsonl))

            for id in [chat.folder, chat.file("conversation.jsonl")] {
                let other = try #require(f.store.urlForItem(withPersistentIdentifier: id))
                f.store.holdPlace(of: id, at: other)
                #expect(!F.exists(other))
            }
        }

        // MARK: Size

        @Test
        func `the folder of a very long conversation`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let chat = try f.add(title: "Long")
            var data = try Data(contentsOf: chat.jsonl)
            for index in 0 ..< 4000 {
                let text = String(repeating: "a long answer, line \(index). ", count: 700)
                try data.append(ConversationLine(encoding: ConversationEntry(
                    id: "m\(index)", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: Self.dayMs + Int64(index)),
                    body: .message(.user(PIUserMessage(content: .blocks(index % 100 == 0 ? [Self.document("\(index).txt", "file.md")] : [.text(PITextContent(text: text))]), timestamp: Self.dayMs))),
                )).raw + Data([0x0A]))
            }
            try data.write(to: chat.jsonl)
            let clock = ContinuousClock()
            for name in ["first", "second"] {
                var rows: [MappedFileProviderEntry] = []
                let time = try clock.measure { rows = try f.store.children(of: chat.folder) }
                print("MEASURE folder of \(data.count / 1_000_000) MB, \(name): \(time), \(rows.count) entries")
                #expect(rows.count == 41 && rows.contains { $0.name == "file 40.md" })
            }
        }

        @Test(arguments: Kind.allCases)
        func `listConversationUserDirectory filters invalid subdirectory names and permits ZWJ emoji names`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "SubdirFilter")
            let subDir = chat.filesURL.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let zwjName = "\u{1F469}\u{200D}\u{1F4BB} Notes.md"
            try Data("ok".utf8).write(to: subDir.appendingPathComponent(zwjName))
            try Data("bad-ctrl".utf8).write(to: subDir.appendingPathComponent("Icon\r"))
            try Data("bad-slash".utf8).write(to: subDir.appendingPathComponent("bad\\name.txt"))

            let subID = chat.userFile("sub")
            let children = try f.store.children(of: subID)
            #expect(children.map(\.name) == [zwjName])
            #expect(try f.store.entry(for: subID).childCount == 1)
            #expect(MappedItemID.parse(children[0].itemIdentifier) == .conversationUserFile(package: chat.path, subpath: "sub/\(zwjName)"))
        }

        @Test(arguments: Kind.allCases)
        func `itemChanged on materialized package subfile writes back whole package and refuses non-package directory`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "PackageWriteBack")

            // 1. Package (.rtfd) inside files/ containing two files.
            let rtfdDir = chat.filesURL.appendingPathComponent("Doc.rtfd", isDirectory: true)
            try FileManager.default.createDirectory(at: rtfdDir, withIntermediateDirectories: true)
            try Data("original-rtf".utf8).write(to: rtfdDir.appendingPathComponent("TXT.rtf"))
            try Data("embedded-image".utf8).write(to: rtfdDir.appendingPathComponent("photo.png"))

            let rtfdID = chat.userFile("Doc.rtfd")
            let mirrorPkg = try f.open(rtfdID)
            let mirrorSubfile = mirrorPkg.appendingPathComponent("TXT.rtf")
            try Data("updated-rtf".utf8).write(to: mirrorSubfile)

            // iOS reports itemChanged on a child URL inside the materialized package!
            _ = try f.store.itemChanged(at: mirrorSubfile)
            #expect(try Data(contentsOf: rtfdDir.appendingPathComponent("TXT.rtf")) == Data("updated-rtf".utf8))
            #expect(try Data(contentsOf: rtfdDir.appendingPathComponent("photo.png")) == Data("embedded-image".utf8))
            #expect(!F.exists(rtfdDir.appendingPathComponent(".fp-stamp")))
            #expect(F.exists(mirrorPkg.deletingLastPathComponent().appendingPathComponent(".fp-stamp")))

            // 2. Non-package regular directory refuses itemChanged instead of overwriting.
            let plainDir = chat.filesURL.appendingPathComponent("PlainFolder", isDirectory: true)
            try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
            try Data("keep-me".utf8).write(to: plainDir.appendingPathComponent("a.txt"))
            let plainID = chat.userFile("PlainFolder")
            let mirrorPlain = try f.open(plainID)
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.itemChanged(at: mirrorPlain.appendingPathComponent("a.txt"))
            }
            #expect(try Data(contentsOf: plainDir.appendingPathComponent("a.txt")) == Data("keep-me".utf8))
        }

        @Test(arguments: Kind.allCases)
        func `itemChanged ignores mirror metadata sidecars and mismatched filenames in convuser slots`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let chat = try f.add(title: "SidecarGuard")
            try FileManager.default.createDirectory(at: chat.filesURL, withIntermediateDirectories: true)
            let realFile = chat.filesURL.appendingPathComponent("report.txt")
            try Data("precious-user-data".utf8).write(to: realFile)

            let userID = chat.userFile("report.txt")
            let mirrorFile = try f.open(userID)
            let slotDir = mirrorFile.deletingLastPathComponent()

            // Sidecars inside the convuser mirror slot must be complete no-ops on itemChanged / saveChange.
            for sidecarName in [".fp-stamp", ".fp-id", ".stage-1234"] {
                let sidecarURL = slotDir.appendingPathComponent(sidecarName, isDirectory: false)
                try Data("sidecar-metadata".utf8).write(to: sidecarURL)
                #expect(try f.store.itemChanged(at: sidecarURL).isEmpty)
                #expect(f.store.saveChange(at: sidecarURL).isEmpty)
            }

            // A stray file with a mismatched filename in the same slot must also never overwrite report.txt.
            let strayURL = slotDir.appendingPathComponent("other.txt", isDirectory: false)
            try Data("stray-content".utf8).write(to: strayURL)
            #expect(try f.store.itemChanged(at: strayURL).isEmpty)
            #expect(f.store.saveChange(at: strayURL).isEmpty)

            #expect(try Data(contentsOf: realFile) == Data("precious-user-data".utf8))
            #expect(f.config.requests.all().isEmpty)
        }
    }

    private extension MappedFileProviderStore {
        func children(of folder: NSFileProviderItemIdentifier, named name: String) -> MappedFileProviderEntry? {
            (try? children(of: folder))?.first { $0.name == name }
        }
    }

#endif
