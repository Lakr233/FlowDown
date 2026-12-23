#if !targetEnvironment(macCatalyst)
    import Combine
    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import OrderedCollections
    @testable import Storage
    import Testing

    /// Two files with the same conversation, one deleted in the Files app. The ones named `control, …` run the same steps
    /// without the trigger.
    @Suite(.serialized, .globalAppState)
    struct FilesDuplicateCopyTests {
        typealias F = DataAreaFixtures

        private enum Step { case deletesExtraInFiles, deletesAnotherInFiles, extraJustGoes }

        /// What there is of the conversation.
        private struct Kept: Equatable {
            /// The entries in its own file; nil when the file is gone.
            var entries: [String]?
            var isMarkedDeleted: Bool
            /// Whether the app lists it; nil where the app does not run.
            var isListed: Bool?
        }

        // MARK: Sync On

        @Test @MainActor
        func `with sync on, deleting the extra copy of a conversation in Files keeps the conversation`() async throws {
            let after = try await Self.withSyncOn(.deletesExtraInFiles)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false, isListed: true)
            // Today: the conversation is marked as deleted and leaves the list; the next launch removes its file.
            #expect(after.request == whole, "once FlowDown carried the delete out")
            #expect(after.relaunch == whole, "after the next launch")
        }

        @Test @MainActor
        func `control, with sync on, deleting another conversation in Files leaves both copies alone`() async throws {
            let after = try await Self.withSyncOn(.deletesAnotherInFiles)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false, isListed: true)
            #expect(after.request == whole)
            #expect(after.relaunch == whole)
        }

        @Test @MainActor
        func `control, with sync on, the conversation stays when its extra copy goes without Files`() async throws {
            let after = try await Self.withSyncOn(.extraJustGoes)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false, isListed: true)
            #expect(after.request == whole)
            #expect(after.relaunch == whole)
        }

        @MainActor
        private static func withSyncOn(_ step: Step) async throws -> (request: Kept, relaunch: Kept) {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let device = try FilesRequestTests.Device("duplicate")
            do {
                let result = try await withSyncOn(step, on: device)
                await device.finish()
                return result
            } catch {
                await device.finish()
                throw error
            }
        }

        @MainActor
        private static func withSyncOn(_ step: Step, on d: FilesRequestTests.Device) async throws -> (request: Kept, relaunch: Kept) {
            try await d.launch()
            let original = try d.add(["a"]), another = try d.add(["b"])
            let extra = try duplicate(original)
            func look() -> Kept {
                Kept(
                    entries: F.exists(original.url) ? (try? d.contents(original).lines.compactMap(\.id)) : nil,
                    isMarkedDeleted: d.deletedAt(original) != nil,
                    isListed: ConversationManager.shared.conversations.value[original.id] != nil,
                )
            }
            await d.quit()
            try await d.launch()
            try #require(look() == Kept(entries: ["a", "newest"], isMarkedDeleted: false, isListed: true))
            await d.quit()

            let files = d.files()
            let shown = try names(in: files, besides: original)
            try #require(shown.contains(original.fileId.rawValue) && shown.contains(extra.fileId.rawValue), "Files shows \(shown)")
            switch step {
            case .deletesExtraInFiles: _ = try files.deleteItem(withIdentifier: extra.fileId)
            case .deletesAnotherInFiles: _ = try files.deleteItem(withIdentifier: another.fileId)
            case .extraJustGoes: try FileManager.default.removeItem(at: extra.url)
            }
            try await d.launch()
            try #require(d.requests.all().isEmpty)
            // What was asked for was done.
            try #require(F.exists(extra.url) == (step == .deletesAnotherInFiles) && F.exists(another.url) == (step != .deletesAnotherInFiles))
            let request = look()
            await d.quit()
            try await d.launch()
            return (request, look())
        }

        // MARK: Sync Off

        @Test
        func `with sync off, deleting the extra copy of a conversation in Files keeps the conversation`() throws {
            let after = try Self.withSyncOff(.deletesExtraInFiles)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false)
            // Today: Files marks the conversation as deleted at once, and the clean-up of the next launch removes its file.
            #expect(after.delete == whole, "right after the delete")
            #expect(after.cleanUp == whole, "after the clean-up at the next launch")
        }

        @Test
        func `control, with sync off, deleting another conversation in Files leaves both copies alone`() throws {
            let after = try Self.withSyncOff(.deletesAnotherInFiles)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false)
            #expect(after.delete == whole)
            #expect(after.cleanUp == whole)
        }

        private static func withSyncOff(_ step: Step) throws -> (delete: Kept, cleanUp: Kept) {
            let group = FileManager.default.temporaryDirectory.appendingPathComponent("duplicate-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: group) }
            let folder = SharedFiles.folderURL(containerURL: group)
            _ = try SharedFiles.prepareFolder(at: folder)
            let localData = FileProviderBridgeContract.sharedLocalDataURL(containerURL: group)
            let state = FileProviderBridgeContract.stateDirectoryURL(containerURL: group)
            let root = localData.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true)
            for url in [root, state] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            let record = ActiveAreaBridgeRecord(
                kind: "local", isDebug: false, iCloudFolderName: "FlowDown", updatedAtMs: ConversationTimestamp.milliseconds(of: Date()),
            )
            try JSONEncoder().encode(record).write(to: state.appendingPathComponent(MappedFileProviderContract.activeAreaFileName))
            let files = MappedFileProviderStore(config: MappedFileProviderConfig(
                sharedFolderURL: folder,
                mirrorRootURL: SharedFiles.mirrorURL(folderURL: folder),
                localDataURL: localData,
                localModelsURL: FileProviderBridgeContract.sharedLocalModelsURL(containerURL: group),
                bridgeStateURL: state,
                copyURL: FilesCopy.rootURL(containerURL: group),
                requests: FilesRequestStore(containerURL: group),
                darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                onDarwinNotify: {},
                now: { Date() },
                localizationProvider: { "en" },
            ))
            defer { files.unregisterLocalStateRegistrations() }

            func add(_ entry: String) throws -> FilesRequestTests.Item {
                let id = F.newId()
                let url = try F.package(id: id, entries: [entry], root: root, creationMs: FilesRequestTests.base)
                return try FilesRequestTests.Item(id: id, path: #require(FDConvStore.relativePath(ofPackage: url, root: root)), url: url)
            }
            let original = try add("a"), another = try add("b")
            let extra = try duplicate(original)
            func look() throws -> Kept {
                try Kept(
                    entries: F.exists(original.url) ? ConvArea.contents(original.url).lines.compactMap(\.id) : nil,
                    isMarkedDeleted: F.exists(ConversationDeletion.markerURL(root: root, conversationId: original.id)),
                )
            }
            let shown = try names(in: files, besides: original)
            try #require(shown.contains(original.fileId.rawValue) && shown.contains(extra.fileId.rawValue), "Files shows \(shown)")
            _ = try files.deleteItem(withIdentifier: step == .deletesAnotherInFiles ? another.fileId : extra.fileId)
            try #require(F.exists(extra.url) == (step == .deletesAnotherInFiles) && F.exists(another.url) == (step != .deletesAnotherInFiles))
            let delete = try look()
            // What every launch runs before it lists the conversations.
            let cleanUp = ConversationDeletion.cleanUp(root: root)
            print("sync off, \(step): the clean-up removed \(cleanUp.removed.map(\.lastPathComponent)), the conversation is \(original.path)")
            return try (delete, look())
        }

        // MARK: Both

        /// A second file with the same conversation beside `original`, named as iCloud names one. The original went on since.
        private static func duplicate(_ original: FilesRequestTests.Item) throws -> FilesRequestTests.Item {
            let name = original.url.deletingPathExtension().lastPathComponent + " 2." + original.url.pathExtension
            let url = original.url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            try FileManager.default.copyItem(at: original.url, to: url)
            let jsonl = ConversationPackage.jsonlURL(package: original.url)
            let newest = ConvArea.user("newest", parent: "a", ms: FilesRequestTests.base + 60000, text: "newest")
            try ConversationFileWriter.appending(newest, to: Data(contentsOf: jsonl)).write(to: jsonl)
            return FilesRequestTests.Item(id: original.id, path: (original.path as NSString).deletingLastPathComponent + "/" + name, url: url)
        }

        /// What Files shows in the folder of `item`.
        private static func names(in files: MappedFileProviderStore, besides item: FilesRequestTests.Item) throws -> [String] {
            let day = (item.path as NSString).deletingLastPathComponent
            return try files.children(of: NSFileProviderItemIdentifier("convdir:\(day)")).map(\.identifier)
        }
    }
#endif
