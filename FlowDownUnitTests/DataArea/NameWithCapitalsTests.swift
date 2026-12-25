#if !targetEnvironment(macCatalyst)
    import Combine
    import ConfigurableKit
    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import OrderedCollections
    @testable import Storage
    import Testing
    import ZIPFoundation

    /// Conversations that are not downloaded, in files and folders a person named. Until one is here its row has the place as
    /// its id, and ids are compared without their capitals.
    @Suite(.serialized, .globalAppState)
    struct NameWithCapitalsTests {
        typealias Device = FilesRequestTests.Device
        typealias F = DataAreaFixtures

        /// A conversation only iCloud has.
        private struct Away {
            let id = F.newId()
            let path: String
            let url: URL
            private let jsonl: Data
            private let placeholder: URL

            init(_ path: String, title: String, in sandbox: DataAreaSandbox) throws {
                self.path = path
                url = sandbox.container.appendingPathComponent("FlowDown/Conversations/\(path)", isDirectory: true)
                jsonl = try F.jsonl(id: id, entries: [title])
                placeholder = try F.placeholder(for: url)
            }

            var fileId: NSFileProviderItemIdentifier { NSFileProviderItemIdentifier("convpkg:\(path)") }
            var info: ConversationInfo { get throws { try ConversationInfo(contents: ConvArea.contents(url)) } }
            var title: String? { get throws { try info.title } }
            var isDeleted: Bool {
                let root = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                return ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: id)) != nil
            }

            func arrive() throws {
                try ConversationPackage.write(jsonl: jsonl, attachments: [:], to: url)
                try FileManager.default.removeItem(at: placeholder)
            }
        }

        @MainActor private static var manager: ConversationManager { .shared }
        @MainActor private static var titles: [String] { manager.conversations.value.values.map(\.title).sorted() }

        @MainActor
        private static func row(at path: String) throws -> Conversation.ID {
            let row = manager.conversations.value.keys.first { manager.files.entry(for: $0)?.packagePath == path }
            return try #require(row, "\(manager.conversations.value.keys)")
        }

        @MainActor
        private static func listAgain() async throws {
            let reconciler = try #require(manager.files.activeReconciler)
            _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
        }

        @MainActor
        private static func with(_ label: String, _ body: @MainActor (Device) async throws -> Void) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let device = try Device(label)
            do { try await body(device) } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }

        // MARK: In the App

        @Test(arguments: ["2025-12/Recipes/Bread.fdconv", "2025-12/\u{C9}t\u{E9}/CR\u{C8}ME 100%25.fdconv"]) @MainActor
        func `a conversation that is not downloaded waits for its file and opens when it arrives`(path: String) async throws {
            try await Self.with("capitals-open") { d in
                let away = try Away(path, title: "Rye", in: d.sandbox)
                try await d.launch()
                let row = try Self.row(at: away.path)
                ChatSelection.shared.select(row)
                let session = ConversationSessionManager.shared.session(for: row)
                await session.waitUntilOpen()
                #expect(session.engine?.isWaitingForDownload == true)

                try away.arrive()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { ChatSelection.shared.latestSelection.identifier == away.id }
                let arrived = ConversationSessionManager.shared.session(for: away.id)
                await arrived.waitUntilOpen()
                #expect(arrived.engine?.openError == nil && arrived.engine?.store.packageURL.standardizedFileURL.path == away.url.standardizedFileURL.path)
                #expect(Self.titles == ["Rye"])
                #expect(Self.manager.files.arrivedConversationId(for: row) == away.id)
            }
        }

        @Test @MainActor
        func `it can be renamed and deleted before it is downloaded`() async throws {
            try await Self.with("capitals-edit") { d in
                let renamed = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: d.sandbox)
                let deleted = try Away("2025-12/Recipes/Soup.fdconv", title: "Soup", in: d.sandbox)
                try await d.launch()
                try Self.manager.editConversation(identifier: Self.row(at: renamed.path)) { $0.update(\.title, to: "Rye") }
                try Self.manager.deleteConversation(identifier: Self.row(at: deleted.path))
                await d.settle()
                #expect(Self.titles == ["Rye"])
                await ConversationManager.finishFileProviderTitles()
                #expect(try d.files().entry(for: renamed.fileId).name == "Rye.fdconv")

                try renamed.arrive()
                try deleted.arrive()
                try await Self.listAgain()
                await d.settle()
                #expect(Self.titles == ["Rye"])
                #expect(try renamed.title == "Rye")
                #expect(deleted.isDeleted && !F.exists(deleted.url) && !renamed.isDeleted)
            }
        }

        @Test @MainActor
        func `it is exported once its file is here`() async throws {
            try await Self.with("capitals-export") { d in
                let away = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: d.sandbox)
                try await d.launch()
                let row = try Self.row(at: away.path)
                try away.arrive()
                let zip = try await Self.manager.exportConversationFile(identifier: row)
                defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
                let folder = d.sandbox.folder.appendingPathComponent("unzipped", isDirectory: true)
                try FileManager.default.unzipItem(at: zip, to: folder)
                let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: file)) == Data(contentsOf: ConversationPackage.jsonlURL(package: away.url)))
            }
        }

        /// The disk of a Mac, where the tests run, cannot have both: the first is only in iCloud's list.
        @Test @MainActor
        func `two names that differ only in capitals are two conversations`() async throws {
            try await Self.with("capitals-two") { d in
                let listed = "2025-12/Recipes/Bread.fdconv"
                let away = try Away("2025-12/recipes/bread.fdconv", title: "Bread", in: d.sandbox)
                let makeScanner = ConversationManager.makePackageScanner
                defer { ConversationManager.makePackageScanner = makeScanner }
                ConversationManager.makePackageScanner = { area in
                    ConversationIndexTests.FakeScanner(DataAreaDiscovery(packages: [listed, away.path].map {
                        DataAreaPackageSnapshot(
                            relativePath: $0, packageURL: area.conversationsURL.appendingPathComponent($0, isDirectory: true),
                            isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1,
                        )
                    }))
                }
                try await d.launch()
                #expect(Self.titles.count == 2)
                let row = try Self.row(at: listed)
                Self.manager.editConversation(identifier: row) { $0.update(\.title, to: "Rye") }
                try Self.manager.deleteConversation(identifier: Self.row(at: away.path))
                await d.settle()
                #expect(Self.titles == ["Rye"])

                try away.arrive()
                try await Self.listAgain()
                await d.settle()
                #expect(away.isDeleted && !F.exists(away.url))
                #expect(Self.titles == ["Rye"])
                #expect(Self.manager.files.packagePath(for: row) == listed)
                #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: d.area.conversationsURL)).map(\.packagePath) == [listed])
            }
        }

        // MARK: Between Data Areas and in Files

        @Test @MainActor
        func `what is changed in it while it stays behind in iCloud is in it after iCloud is on again`() async throws {
            try await SyncedDevice.with("capitals-areas") { device in
                let away = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: device.sandbox)
                _ = try await device.launch()
                let row = try Self.row(at: away.path)
                _ = try await device.setSync(false)
                try #require(Self.manager.conversation(identifier: row) == nil)
                Self.manager.editConversation(identifier: row) { $0.update(\.title, to: "Rye") }
                await device.settle()

                _ = try await device.setSync(true)
                #expect(device.titlesInApp == ["Rye"])
                try away.arrive()
                try await Self.listAgain()
                await device.settle()
                #expect(device.titlesInApp == ["Rye"])
                #expect(try away.title == "Rye")
            }
        }

        @Test @MainActor
        func `what is changed in Files reaches it when it arrives`() async throws {
            try await Self.with("capitals-files") { d in
                let renamed = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: d.sandbox)
                let deleted = try Away("2025-12/Recipes/Soup.fdconv", title: "Soup", in: d.sandbox)
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: renamed.fileId, toName: "Rye.fdconv")
                _ = try d.files().deleteItem(withIdentifier: deleted.fileId)
                try await d.launch()
                try renamed.arrive()
                try deleted.arrive()
                try await Self.listAgain()
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(Self.titles == ["Rye"])
                #expect(try renamed.title == "Rye")
                #expect(deleted.isDeleted && !F.exists(deleted.url) && !renamed.isDeleted)
            }
        }

        // MARK: What 706 to 708 Stored

        /// The id of a row that waits was its path without the capitals, and what was changed in it was stored under that path.
        private static func store708(rows paths: [String], edits: String = "[]", at file: URL, in index: ConversationIndex) throws {
            for path in paths {
                try index.upsert(ConversationIndexEntry(id: "fdconv-pending:\(path.lowercased())", packagePath: path, createdMs: F.creationMs))
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(edits.utf8).write(to: file)
        }

        /// What the app reads its drafts from when it is started.
        private final class StoredDrafts {
            @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
            var objects: [Conversation.ID: RichEditorView.Object]
        }

        @Test(arguments: [true, false]) @MainActor
        func `a rename and a favourite that an earlier version stored reach their conversations`(areHere: Bool) async throws {
            try await Self.with("capitals-708-edits") { d in
                try await d.launch()
                let (indexFile, edits) = (ConversationIndex.defaultFileURL(for: d.area), PendingConversationEdits.fileURL(root: d.area.conversationsURL))
                await d.quit()
                let renamed = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: d.sandbox)
                let favourite = try Away("2025-12/Recipes/100% Soup.fdconv", title: "Soup", in: d.sandbox)
                let index = try ConversationIndex(fileURL: indexFile, rootIdentity: d.area.identity)
                try #require(!index.needsFullRebuild)
                try Self.store708(rows: [renamed.path, favourite.path], edits: """
                [{"creationMs":1765785867123,"packagePath":"2025-12/recipes/bread.fdconv","title":"Rye","updatedAtMs":1766000000000},
                {"creationMs":1765785867123,"isFavorite":true,"packagePath":"2025-12/recipes/100% soup.fdconv","updatedAtMs":1766000000001}]
                """, at: edits, in: index)
                index.close()

                if areHere {
                    try renamed.arrive()
                    try favourite.arrive()
                }
                try await d.launch()
                try await Self.listAgain()
                await d.settle()
                if !areHere {
                    #expect(Self.titles.contains("Rye"))
                    try renamed.arrive()
                    try favourite.arrive()
                    try await Self.listAgain()
                    await d.settle()
                }
                #expect(Self.titles == ["Rye", "Soup"])
                #expect(try renamed.title == "Rye")
                #expect(try favourite.info.isFavorite == true)
                #expect(PendingConversationEdits.all(in: edits).isEmpty)
            }
        }

        /// The other one has a row already, or is new and looked at last.
        @Test(arguments: [("2025-12/Recipes/Bread.fdconv", true), ("2025-12/\u{130}stanbul.fdconv", false)])
        func `changes stored under a path that another conversation has stay with that one`(path: String, hasRow: Bool) throws {
            try Self.withIndex("capitals-708-two") { area, index, list in
                let other = path.lowercased()
                let file = PendingConversationEdits.fileURL(root: area.conversationsURL)
                try Self.store708(rows: [path], edits: """
                [{"creationMs":1765785867123,"packagePath":"\(other)","title":"Rye","updatedAtMs":1766000000000}]
                """, at: file, in: index)
                if hasRow { try index.upsert(ConversationIndexEntry(id: F.newId(), packagePath: other, createdMs: F.creationMs)) }
                _ = list(DataAreaDiscovery(packages: [path, other].map {
                    DataAreaPackageSnapshot(
                        relativePath: $0, packageURL: area.conversationsURL.appendingPathComponent($0, isDirectory: true),
                        isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1,
                    )
                }))
                #expect(try Set(index.allEntries().map(\.packagePath)) == [path, other])
                #expect(PendingConversationEdits.all(in: file).map(\.packagePath) == [other])
            }
        }

        /// A change made in Files was stored under the real path, one with an id is for that conversation wherever it is.
        @Test
        func `what was changed last counts when both paths have changes`() throws {
            try Self.withIndex("capitals-708-both") { area, index, list in
                let path = "2025-12/Recipes/Bread.fdconv", id = F.newId()
                let file = PendingConversationEdits.fileURL(root: area.conversationsURL)
                try F.placeholder(for: area.conversationsURL.appendingPathComponent(path, isDirectory: true))
                try Self.store708(rows: [path], edits: """
                [{"creationMs":1765785867123,"packagePath":"2025-12/recipes/bread.fdconv","title":"Rye","updatedAtMs":1766000000002},
                {"creationMs":1765785867123,"isFavorite":true,"packagePath":"\(path)","title":"Wheat","updatedAtMs":1766000000001},
                {"conversationId":"\(id)","creationMs":1765785867123,"packagePath":"2025-12/recipes/bread.fdconv","title":"Oat","updatedAtMs":1766000000003}]
                """, at: file, in: index)
                _ = list(nil)
                let edits = PendingConversationEdits.all(in: file)
                #expect(edits.count == 2 && edits.contains { $0.conversationId == id && $0.title == "Oat" && $0.packagePath != path })
                let edit = try #require(edits.first { $0.conversationId == nil })
                #expect(edit.packagePath == path && edit.title == "Rye" && edit.isFavorite == true)
            }
        }

        @Test(arguments: [true, false]) @MainActor
        func `a draft that an earlier version stored is with its conversation after the index was made again`(isHere: Bool) async throws {
            try await Self.with("capitals-708-draft") { d in
                let before = Self.manager.temporaryEditorObjects
                defer { Self.manager.temporaryEditorObjects = before }
                let away = try Away("2025-12/Recipes/Bread.fdconv", title: "Bread", in: d.sandbox)
                StoredDrafts().objects = ["fdconv-pending:2025-12/recipes/bread.fdconv": .init(text: "Two loaves")]
                Self.manager.temporaryEditorObjects = ConversationManager.underLowercaseIds(StoredDrafts().objects)
                if isHere { try away.arrive() }
                // There is no index yet.
                try await d.launch()
                if !isHere {
                    try away.arrive()
                    try await Self.listAgain()
                    await d.settle()
                }
                #expect(Self.manager.getRichEditorObject(identifier: away.id)?.text == "Two loaves")
                #expect(Self.manager.temporaryEditorObjects.count == 1)
            }
        }

        @Test
        func `an old id stands for a conversation only when no other one can be meant`() {
            func row(_ path: String, isHere: Bool = true) -> ConversationIndexEntry {
                ConversationIndexEntry(id: isHere ? F.newId() : ConversationIndex.placeholderId(forPackagePath: path), packagePath: path, createdMs: F.creationMs, isDownloaded: isHere)
            }
            func arrived(_ rows: [ConversationIndexEntry]) -> String? {
                let list = ConversationFileList()
                list.adopt(indexEntries: rows, pendingEdits: [])
                return list.arrivedConversationId(for: "fdconv-pending:2025-12/recipes/bread.fdconv")
            }
            let bread = row("2025-12/Recipes/Bread.fdconv"), exact = row("2025-12/recipes/bread.fdconv")
            #expect(arrived([bread, row("2025-12/Recipes/Soup.fdconv")]) == bread.id)
            #expect(arrived([bread, exact]) == exact.id)
            #expect(arrived([bread, row("2025-12/RECIPES/bread.fdconv")]) == nil)
            #expect(arrived([bread, row("2025-12/RECIPES/bread.fdconv", isHere: false)]) == nil)
            #expect(arrived([row("2025-12/Recipes/Bread.fdconv", isHere: false)]) == nil)
        }

        // MARK: Rows

        @Test(arguments: ["2025-12/2025-12-15/08-04-27-0a1b2c3d.fdconv", "2025-12/Recipes/Bread.fdconv", "\u{130}stanbul/100%25 \u{39F}\u{394}\u{39F}\u{3A3} E\u{301}.fdconv"])
        func `the id of a row has the place as it is written`(path: String) throws {
            let id = ConversationIndex.placeholderId(forPackagePath: path)
            #expect(id == id.lowercased())
            #expect(try Array(#require(ConversationIndex.packagePath(fromPlaceholderId: id)).utf8) == Array(path.utf8))
            #expect(SyncLog.name(id) == SyncLog.package(path))
        }

        @Test
        func `a name the app gave is in the id as it always was`() {
            let path = "2025-12/2025-12-15/08-04-27-0a1b2c3d.fdconv"
            #expect(ConversationIndex.placeholderId(forPackagePath: path) == "fdconv-pending:\(path)")
            #expect(ConversationIndex.packagePath(fromPlaceholderId: "fdconv-pending:2025-12/recipes/100% rye.fdconv") == "2025-12/recipes/100% rye.fdconv")
        }

        private static func withIndex(_ label: String, _ body: (any DataArea, ConversationIndex, (DataAreaDiscovery?) -> ConversationIndexReconciler.ReconcileStats) throws -> Void) throws {
            try DataAreaSandbox.with(label) { sandbox in
                let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
                let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
                let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: ConversationIndexTests.FakeScanner())
                defer {
                    reconciler.stopAndWait()
                    index.close()
                }
                try body(area, index) { listed in
                    reconciler.reconcile(discovery: listed ?? LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL))
                }
            }
        }

        @Test
        func `a row that an earlier version made has its place again`() throws {
            try Self.withIndex("capitals-old-row") { area, index, list in
                let path = "2025-12/Recipes/Bread.fdconv", old = "fdconv-pending:2025-12/recipes/bread.fdconv"
                try F.placeholder(for: area.conversationsURL.appendingPathComponent(path, isDirectory: true))
                try index.upsert(ConversationIndexEntry(id: old, packagePath: path, createdMs: F.creationMs))
                let stats = list(nil)
                let rows = try index.allEntries()
                let row = try #require(rows.first)
                #expect(rows.count == 1 && ConversationIndex.packagePath(fromPlaceholderId: row.id) == path)
                #expect(stats.replacedPlaceholders == [old: row.id])
                #expect(list(nil).changed == false)
            }
        }

        @Test
        func `a damaged file does not have the row of one whose name differs only in capitals`() throws {
            try Self.withIndex("capitals-damaged") { area, index, list in
                let path = "2025-12/Recipes/Bread.fdconv"
                let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
                try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
                try Data("nothing\n".utf8).write(to: ConversationPackage.jsonlURL(package: package))
                _ = list(nil)
                let row = try #require(index.allEntries().first)
                #expect(row.problem == .unreadable && row.packagePath == path)
                #expect(row.id != ConversationIndex.brokenIdPrefix + path.lowercased())
            }
        }
    }
#endif
