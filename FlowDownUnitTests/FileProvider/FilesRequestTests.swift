#if !targetEnvironment(macCatalyst)
    import Combine
    import FileProvider
    @testable import FlowDown
    import Foundation
    import OrderedCollections
    import os
    @testable import Storage
    import Testing

    /// What a person changes in Files while the data is in iCloud, carried out by the app: the extension's own store on one
    /// side, the app as it starts on the other, and an iCloud container in a temporary folder.
    @Suite(.serialized, .globalAppState)
    struct FilesRequestTests {
        static let base: Int64 = 1_766_300_000_000
        private static var nowMs: Int64 { ConversationTimestamp.milliseconds(of: Date()) }

        @MainActor
        final class Device {
            let sandbox: DataAreaSandbox
            let group: URL
            let secrets = SecretStore(backend: FakeKeychainBackend())
            let token = OSAllocatedUnfairLock<Data?>(initialState: DataAreaSandbox.tokenA)
            /// The time in Files.
            let clock = OSAllocatedUnfairLock<Date?>(initialState: nil)
            var area: (any DataArea)!

            private let savedSource = FDConvSession.packageRootSource
            private let savedSync = SyncSettings.isSyncEnabled
            private let savedGuide = ConversationManager.shouldShowGuideMessage
            private let savedModelSecrets = ModelManager.shared.secretStore
            private let savedMCPSecrets = MCPService.shared.secretStore
            private let savedAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

            init(_ label: String) throws {
                sandbox = try DataAreaSandbox(label)
                group = sandbox.folder.appendingPathComponent("group", isDirectory: true)
                try FileManager.default.createDirectory(at: FileProviderBridgeContract.stateDirectoryURL(containerURL: group), withIntermediateDirectories: true)
                ChatSelection.shared.select(.none)
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
                ConversationManager.shouldShowGuideMessage = false
                SyncSettings.setSyncEnabled(true)
                // What an erase would otherwise touch outside the sandbox.
                let localModels = group.appendingPathComponent("LocalModels", isDirectory: true)
                DataMaintenance.secretStore = secrets
                DataMaintenance.localModelDirProvider = { localModels }
                DataMaintenance.appGroupCloudModelsURL = { nil }
                DataMaintenance.evaluationDeleteHandler = { _ in }
            }

            var requests: FilesRequestStore { FilesRequestStore(containerURL: group) }
            var copy: URL { FilesCopy.rootURL(containerURL: group) }

            /// The app starts: it opens the data, lists it and carries out what waits.
            func launch() async throws {
                try await openData()
                await settle()
            }

            /// `launch()`, up to where something in Files could be carried out. `versions` are there from the start.
            func openData(versions: FakeVersionProvider? = nil) async throws {
                let (sandbox, group, token) = (sandbox, group, token)
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { versions ?? FakeVersionProvider() }
                FDConvDataArea.fileProviderContainerURLProvider = { group }
                ConversationManager.fileProviderContainerURLProvider = { group }
                FDConvDataArea.environmentProvider = { syncEnabled in
                    let account = token.withLock { $0 }
                    // Every account has a container of its own.
                    let container = account == DataAreaSandbox.tokenB ? sandbox.folder.appendingPathComponent("containerB", isDirectory: true) : sandbox.container
                    try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
                    return DataAreaEnvironment(ubiquityContainer: account.map { _ in container }, ubiquityIdentityToken: account, syncEnabled: syncEnabled, isDebug: false)
                }
                FDConvSession.packageRootSource = .init(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })
                let opened = try await DataAreaQueue.shared.perform { try FDConvDataArea.reopen(post: false) }
                sandbox.track(opened.area)
                area = opened.area
                await ConversationManager.switchDataArea(to: opened.area)
                await SmallFilesCoordinator.shared.activate(area: opened.area, secretStore: secrets)
            }

            func settle() async {
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                await FilesRequestRunner.shared.run()
                await DataAreaQueue.drainAllQueues()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                FilesCopyKeeper.shared.changed(everything: true)
                await FilesCopyKeeper.shared.drainForTesting()
            }

            func quit() async {
                // A round that is still running ends under the hook it began with, and none begins after it.
                FilesCopyKeeper.shared.closeForTesting()
                await FilesRequestRunner.shared.run()
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                await ConversationManager.shared.files.resetAndStopReconciler()
                await SmallFilesCoordinator.shared.deactivate()
                await DataAreaQueue.drainAllQueues()
                FilesCopyKeeper.shared.closeForTesting()
                ConversationManager.resetFileProviderBridgeForTesting()
                FDConvDataArea.resetForTesting()
            }

            func finish() async {
                await quit()
                DataMaintenance.resetHooksForTesting()
                FDConvSession.packageRootSource = savedSource
                SyncSettings.setSyncEnabled(savedSync)
                ConversationManager.shouldShowGuideMessage = savedGuide
                ModelManager.shared.secretStore = savedModelSecrets
                MCPService.shared.secretStore = savedMCPSecrets
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = savedAutoCreate
                ConversationManager.shared.scanAll()
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                sandbox.finish()
            }

            /// The Files extension, a process of its own.
            func files() -> MappedFileProviderStore {
                let folder = SharedFiles.folderURL(containerURL: group)
                let clock = clock
                return MappedFileProviderStore(config: MappedFileProviderConfig(
                    sharedFolderURL: folder,
                    mirrorRootURL: SharedFiles.mirrorURL(folderURL: folder),
                    localDataURL: FileProviderBridgeContract.sharedLocalDataURL(containerURL: group),
                    localModelsURL: group.appendingPathComponent("LocalModels", isDirectory: true),
                    bridgeStateURL: FileProviderBridgeContract.stateDirectoryURL(containerURL: group),
                    copyURL: copy,
                    requests: requests,
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: {},
                    now: { clock.withLock { $0 } ?? Date() },
                    localizationProvider: { "en" },
                ))
            }

            // MARK: The Archive

            @discardableResult
            func add(_ entries: [String], in area: (any DataArea)? = nil) throws -> Item {
                let area = area ?? self.area!
                let id = DataAreaFixtures.newId()
                let url = try DataAreaFixtures.package(id: id, entries: entries, root: area.conversationsURL, creationMs: FilesRequestTests.base)
                return Item(id: id, path: FDConvStore.relativePath(ofPackage: url, root: area.conversationsURL)!, url: url)
            }

            func addModel(_ id: String, endpoint: String = "https://api.example.com/v1/chat/completions") throws -> URL {
                let model = CloudModelFile(
                    objectId: id, deviceId: "d", model_identifier: "m", model_list_endpoint: "", creation: Date(), modified: Date(timeIntervalSince1970: 1_766_300_000),
                    endpoint: endpoint, name: "Model \(id)", modifiedMs: FilesRequestTests.base,
                )
                try SmallFileStore.save(model, in: area)
                return SmallFileKind.model.fileURL(in: area, id: id)
            }

            func package(ofId id: String) -> URL? { FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL) }

            func contents(_ item: Item) throws -> ConversationFileContents {
                try ConversationFileContents.parse(Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)))
            }

            func model(_ url: URL) throws -> CloudModelFile { try CloudModelFile.decode(from: Data(contentsOf: url)) }
            func deletedAt(_ item: Item) -> ConversationDeletion.Marker? {
                ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: item.id))
            }
        }

        struct Item {
            let id: String, path: String, url: URL
            var fileId: NSFileProviderItemIdentifier { NSFileProviderItemIdentifier("convpkg:\(path)") }
        }

        @MainActor
        private func with(_ label: String, _ body: @MainActor (Device) async throws -> Void) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let device = try Device(label)
            do { try await body(device) } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }

        /// Opens the item in Files, adds a message there and saves.
        private func write(_ entry: String, after parent: String?, to item: Item, in files: MappedFileProviderStore) throws {
            let mirror = try #require(files.urlForItem(withPersistentIdentifier: item.fileId))
            try files.startProvidingItem(at: mirror)
            let jsonl = ConversationPackage.jsonlURL(package: mirror)
            try ConversationFileWriter.appending(Self.message(entry, after: parent), to: Data(contentsOf: jsonl)).write(to: jsonl)
            try files.itemChanged(at: mirror)
        }

        private static func message(_ id: String, after parent: String?, ms: Int64? = nil) -> ConversationEntry {
            let ms = ms ?? nowMs
            return ConversationEntry(
                id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms),
                body: .message(.user(PIUserMessage(content: .text(id), timestamp: ms))),
            )
        }

        private static func append(_ entry: ConversationEntry, to item: Item) throws {
            let jsonl = ConversationPackage.jsonlURL(package: item.url)
            try ConversationFileWriter.appending(entry, to: Data(contentsOf: jsonl)).write(to: jsonl)
        }

        private static func title(_ contents: ConversationFileContents) -> String? { ConversationInfo(contents: contents).title }

        // MARK: Carried Out

        @Test @MainActor
        func `changes made in Files while FlowDown does not run are in the archive after it opens`() async throws {
            try await with("files-offline") { d in
                try await d.launch()
                let deleted = try d.add(["a"]), renamed = try d.add(["b"]), edited = try d.add(["c"]), untouched = try d.add(["d"])
                let model = try d.addModel("m1"), other = try d.addModel("m2"), goingModel = try d.addModel("m3")
                await d.quit()
                try await d.launch()
                #expect(FilesCopyState.read(root: d.copy)?.isComplete == true)
                let bytes = try [ConversationPackage.jsonlURL(package: untouched.url), other].map { try Data(contentsOf: $0) }
                await d.quit()

                let files = d.files()
                #expect(try files.children(of: MappedRootKind.cloudModels.itemIdentifier).count == 3)
                _ = try files.deleteItem(withIdentifier: deleted.fileId)
                _ = try files.renameItem(withIdentifier: renamed.fileId, toName: "From Files.fdconv")
                try write("c2", after: "c", to: edited, in: files)
                _ = try files.renameItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:m1.fdmodel"), toName: "Model From Files.fdmodel")
                _ = try files.deleteItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:m3.fdmodel"))
                let importedId = DataAreaFixtures.newId()
                let source = try DataAreaFixtures.package(id: importedId, entries: ["i"], root: d.sandbox.folder.appendingPathComponent("elsewhere"))
                _ = try files.importDocument(at: source, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                #expect(d.requests.all().count == 6)
                // Nothing is carried out by the extension.
                #expect(DataAreaFixtures.exists(deleted.url) && d.package(ofId: importedId) == nil)

                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(!DataAreaFixtures.exists(deleted.url) && d.deletedAt(deleted) != nil)
                #expect(try Self.title(d.contents(renamed)) == "From Files")
                #expect(try d.contents(edited).lines.contains { $0.id == "c2" })
                #expect(try d.model(model).name == "Model From Files")
                #expect(!DataAreaFixtures.exists(goingModel) && SmallFileStore.hasDeletionMarker(id: "m3", kind: .model, in: d.area))
                #expect(d.package(ofId: importedId) != nil)
                #expect(try [ConversationPackage.jsonlURL(package: untouched.url), other].map { try Data(contentsOf: $0) } == bytes)
                // The app shows it too, and Files goes on showing the same.
                #expect(ConversationManager.shared.conversations.value[deleted.id] == nil)
                #expect(ConversationManager.shared.conversations.value[renamed.id]?.title == "From Files")
                // As after a rename in the app, no title is made over it.
                #expect(ConversationInfo(contents: try d.contents(renamed)).autoRename == false)
                ConversationManager.shared.applyFallbackTitle("First message", to: renamed.id)
                #expect(ConversationManager.shared.conversations.value[renamed.id]?.title == "From Files")
                #expect(ModelManager.shared.cloudModels.value.map(\.name).sorted() == ["Model From Files", "Model m2"])
                // Files gets its names from a list the app writes a moment later.
                await ConversationManager.finishFileProviderTitles()
                let after = d.files()
                #expect(throws: (any Error).self) { try after.entry(for: deleted.fileId) }
                #expect(try after.entry(for: renamed.fileId).name == "From Files.fdconv")
            }
        }

        @Test(arguments: FilesRequestRunner.Step.allCases) @MainActor
        func `an app stopped after any step carries every change out once`(step: FilesRequestRunner.Step) async throws {
            try await with("files-killed") { d in
                try await d.launch()
                let deleted = try d.add(["a"]), renamed = try d.add(["b"]), edited = try d.add(["c"])
                let model = try d.addModel("m1")
                await d.settle()
                await d.quit()
                try await d.launch()
                await d.quit()
                let files = d.files()
                _ = try files.deleteItem(withIdentifier: deleted.fileId)
                _ = try files.renameItem(withIdentifier: renamed.fileId, toName: "New.fdconv")
                try write("c2", after: "c", to: edited, in: files)
                _ = try files.renameItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:m1.fdmodel"), toName: "New.fdmodel")
                let importedId = DataAreaFixtures.newId()
                let source = try DataAreaFixtures.package(id: importedId, entries: ["i"], root: d.sandbox.folder.appendingPathComponent("elsewhere"))
                _ = try files.importDocument(at: source, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                let imported = try #require(d.requests.all().last).path
                let renameEntry = try #require(d.requests.all().first { $0.action == .renameConversation }).entryId

                // Each launch gets one request further: every one is stopped once, and all that follows with it.
                let stopped = OSAllocatedUnfairLock(initialState: (requests: Set<String>(), isDead: false))
                for _ in 0 ..< 5 {
                    stopped.withLock { $0.isDead = false }
                    FilesRequestRunner.shared.setStepHookForTesting { at, request in
                        try stopped.withLock {
                            if at == step, $0.requests.insert(request.id).inserted { $0.isDead = true }
                            if $0.isDead { throw CancellationError() }
                        }
                    }
                    try await d.openData()
                    await FilesRequestRunner.shared.run()
                    await d.quit()
                }
                #expect(stopped.withLock { $0.requests.count } == 5)
                try await d.launch()
                #expect(d.requests.all().isEmpty)

                #expect(!DataAreaFixtures.exists(deleted.url) && d.deletedAt(deleted) != nil)
                #expect(try d.contents(renamed).lines.count(where: { $0.id == renameEntry }) == 1)
                #expect(try d.contents(edited).lines.count(where: { $0.id == "c2" }) == 1)
                #expect(try d.contents(edited).lines.map(\.id) == ["c", "c2"])
                #expect(try d.model(model).name == "New")
                let everything = try FileManager.default.subpathsOfDirectory(atPath: d.area.conversationsURL.path)
                #expect(everything.filter { $0.hasSuffix(".fdconv") }.sorted() == [renamed.path, edited.path, imported].sorted())
            }
        }

        // MARK: Both Sides

        @Test @MainActor
        func `a conversation that went on after its delete in Files stays and comes back there`() async throws {
            try await with("files-went-on") { d in
                try await d.launch()
                let item = try d.add(["a"]), quiet = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                for each in [item, quiet] { _ = try d.files().deleteItem(withIdentifier: each.fileId) }
                // On another device, before it knew.
                try Self.append(Self.message("later", after: "a", ms: Self.nowMs + 5000), to: item)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try d.contents(item).lines.contains { $0.id == "later" })
                #expect(d.deletedAt(item) == nil)
                #expect(try d.files().entry(for: item.fileId).isDownloaded == true)
                #expect(!DataAreaFixtures.exists(quiet.url))
            }
        }

        /// More than the extension reads at once.
        @Test @MainActor
        func `a very large conversation is renamed and deleted in Files as any other`() async throws {
            try await with("files-large") { d in
                try await d.launch()
                let ahead = Self.nowMs + 3_600_000
                let items = try [d.add([]), d.add([])]
                for item in items {
                    // Another device's clock is ahead, and its message is not the last one in the file.
                    try Self.append(Self.message("ahead", after: nil, ms: ahead), to: item)
                    let long = ConversationEntry(
                        id: "long", parentId: "ahead", timestamp: ConversationTimestamp.string(milliseconds: Self.base),
                        body: .message(.user(PIUserMessage(content: .text(String(repeating: "long ", count: 1 << 20)), timestamp: Self.base))),
                    )
                    try Self.append(long, to: item)
                }
                await d.quit()
                try await d.launch()
                await d.quit()
                let copied = ConversationPackage.jsonlURL(package: FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(items[0].path))
                let before = try Data(contentsOf: copied)
                #expect(before.count > 5 << 20)

                let files = d.files()
                #expect(try files.renameItem(withIdentifier: items[0].fileId, toName: "New.fdconv").entry.name == "New.fdconv")
                #expect(try files.entry(for: items[0].fileId).name == "New.fdconv")
                #expect(try Data(contentsOf: copied) == before)
                _ = try files.deleteItem(withIdentifier: items[1].fileId)
                let requests = d.requests.all()
                #expect(requests.map(\.action) == [.renameConversation, .deleteConversation] && requests.map(\.conversationId) == items.map(\.id))
                #expect(requests.allSatisfy { $0.createdMs == ahead + 1 }, "later than all the person saw")

                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(items[0])) == "New")
                #expect(!DataAreaFixtures.exists(items[1].url) && d.deletedAt(items[1]) != nil)
            }
        }

        /// The copy does not say the first name, so both had the same time.
        @Test @MainActor
        func `the last name a very large conversation gets in Files counts, and deleting it after that deletes it`() async throws {
            try await with("files-large-twice") { d in
                try await d.launch()
                let ahead = Self.nowMs + 3_600_000
                let items = try [d.add([]), d.add([])]
                for item in items {
                    try Self.append(ConversationEntry(
                        id: "long", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: ahead),
                        body: .message(.user(PIUserMessage(content: .text(String(repeating: "long ", count: 1 << 20)), timestamp: ahead))),
                    ), to: item)
                }
                await d.quit()
                try await d.launch()
                await d.quit()
                for item in items {
                    for name in ["One", "Two", "Three"] { _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "\(name).fdconv") }
                }
                try d.files().deleteItem(withIdentifier: items[1].fileId)
                #expect(d.requests.all().map { $0.createdMs - ahead } == [1, 2, 3, 1, 2, 3, 4])

                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(items[0])) == "Three")
                #expect(!DataAreaFixtures.exists(items[1].url) && d.deletedAt(items[1]) != nil)
            }
        }

        /// The change after the first one crashed the extension, and the first one was dropped.
        @Test @MainActor
        func `a model with the largest time there is can be changed in Files, and so can everything after it`() async throws {
            try await with("files-largest-time") { d in
                try await d.launch()
                let item = try d.add(["a"]), url = try d.addModel("m1")
                var model = try d.model(url)
                model.modifiedMs = .max
                try model.encode().write(to: url)
                await d.quit()
                try await d.launch()
                await d.quit()
                for name in ["One", "Two", "Three"] {
                    _ = try d.files().renameItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:m1.fdmodel"), toName: "\(name).fdmodel")
                }
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                #expect(d.requests.all().map(\.name) == ["One", "Two", "Three", "New"])

                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try d.model(url).name == "Three")
                #expect(try Self.title(d.contents(item)) == "New")
            }
        }

        @Test @MainActor
        func `both sides changing one conversation keep every message`() async throws {
            try await with("files-both") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                let files = d.files()
                try write("in-files", after: "a", to: item, in: files)
                try Self.append(Self.message("in-app", after: "a"), to: item)
                try await d.launch()
                let ids = Set(try d.contents(item).lines.compactMap(\.id))
                #expect(ids.isSuperset(of: ["a", "in-files", "in-app"]))
                let inCopy = FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path, isDirectory: true)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: inCopy)) == Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)))
            }
        }

        @Test(arguments: [true, false]) @MainActor
        func `the later title or model name counts by when the person gave it`(filesIsLater: Bool) async throws {
            try await with("files-time") { d in
                try await d.launch()
                let item = try d.add(["a"])
                let model = try d.addModel("m1")
                await d.quit()
                try await d.launch()
                // Files reads the title here first, and it is the old one until FlowDown has written the new one.
                await ConversationManager.finishFileProviderTitles()
                await d.quit()
                let inFiles = Self.nowMs - 60000
                d.clock.withLock { $0 = Date(timeIntervalSince1970: TimeInterval(inFiles) / 1000) }
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "Files.fdconv")
                _ = try d.files().renameItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:m1.fdmodel"), toName: "Files.fdmodel")
                // On another device; carried out after both.
                let elsewhere = inFiles + (filesIsLater ? -30000 : 30000)
                try Self.append(ConversationEntry(
                    id: "other-title", parentId: "a", timestamp: ConversationTimestamp.string(milliseconds: elsewhere), body: .sessionInfo(name: "Elsewhere"),
                ), to: item)
                var changed = try d.model(model)
                changed.name = "Elsewhere"
                changed.modifiedMs = elsewhere
                try SmallFileStore.save(changed, in: d.area)

                try await d.launch()
                #expect(d.requests.all().isEmpty)
                let expected = filesIsLater ? "Files" : "Elsewhere"
                #expect(try Self.title(d.contents(item)) == expected)
                #expect(ConversationManager.shared.conversations.value[item.id]?.title == expected)
                #expect(try d.model(model).name == expected)
                #expect(try d.model(model).modifiedMs == (filesIsLater ? inFiles : elsewhere))
                await ConversationManager.finishFileProviderTitles()
                #expect(try d.files().entry(for: item.fileId).name == "\(expected).fdconv")
            }
        }

        // MARK: Accounts, Sync and Wiping

        @Test @MainActor
        func `signed out at one launch and back at the next loses no change and makes it once`() async throws {
            try await with("files-signed-out") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                let archive = d.area.rootURL
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "Kept.fdconv")
                let request = try #require(d.requests.all().first)
                let before = try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url))

                d.token.withLock { $0 = nil }
                try? await d.launch()
                #expect(!DataAreaFixtures.exists(d.copy))
                #expect(d.requests.all() == [request])
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)) == before)
                await d.quit()

                d.token.withLock { $0 = DataAreaSandbox.tokenA }
                try await d.launch()
                #expect(d.area.rootURL.path == archive.path)
                #expect(d.requests.all().isEmpty)
                #expect(try d.contents(item).lines.count(where: { $0.id == request.entryId }) == 1)
                #expect(try Self.title(d.contents(item)) == "Kept")
                #expect(FilesCopyState.read(root: d.copy)?.areaId == request.areaId)
            }
        }

        @Test @MainActor
        func `another account gets neither the changes nor the copy of the one before`() async throws {
            try await with("files-other-account") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                d.token.withLock { $0 = DataAreaSandbox.tokenB }
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(DataAreaFixtures.exists(item.url))
                #expect(try d.files().children(of: MappedRootKind.conversations.itemIdentifier).isEmpty)
            }
        }

        @Test @MainActor
        func `wiping the data drops the changes that wait and the copy`() async throws {
            try await with("files-wiped") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "Never.fdconv")
                FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
                try await d.openData()
                await FilesRequestRunner.shared.run()
                #expect(d.requests.all().count == 1)
                await FilesRequestRunner.shared.wipe()
                #expect(d.requests.all().isEmpty)
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                FilesCopyKeeper.shared.resume()
                await d.settle()
                #expect(try Self.title(d.contents(item)) != "Never")
                // Made again from what the archive has.
                #expect(FilesCopyState.read(root: d.copy)?.isComplete == true)
            }
        }

        // MARK: Not Downloaded

        @Test @MainActor
        func `a change to something not downloaded waits for it and holds up nothing else`() async throws {
            try await with("files-waits") { d in
                try await d.launch()
                let away = try d.add(["a"]), here = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                let kept = d.sandbox.folder.appendingPathComponent("kept.fdconv")
                try FileManager.default.moveItem(at: away.url, to: kept)
                let placeholder = try DataAreaFixtures.placeholder(for: away.url)
                for item in [away, here] { _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv") }
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [away.path])
                #expect(try Self.title(d.contents(here)) == "New")
                #expect(DataAreaFixtures.exists(placeholder) && !DataAreaFixtures.exists(away.url))

                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: kept, to: away.url)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(away)) == "New")
            }
        }

        @Test @MainActor
        func `opening the folder of a conversation still in iCloud asks iCloud for it, once`() async throws {
            try await with("files-folder-away") { d in
                try await d.launch()
                let away = try d.add(["a"]), whole = d.sandbox.folder.appendingPathComponent("whole.fdconv", isDirectory: true)
                await d.quit()
                try FileManager.default.moveItem(at: away.url, to: whole)
                let placeholder = try DataAreaFixtures.placeholder(for: away.url)
                try await d.launch()

                // What is asked for from here on.
                let asked = DataAreaNotes<String>(), areaId = try #require(FilesCopyKeeper.shared.target?.areaId)
                let area = ICloudDataArea(rootURL: d.area.rootURL, identity: d.area.identity, versions: FakeVersionProvider(), download: { asked.add($0.lastPathComponent) })
                FilesCopyKeeper.shared.open(area: area, areaId: areaId, containerURL: d.group)
                func looks() async throws {
                    await FilesRequestRunner.shared.run()
                    try await Task.sleep(for: .milliseconds(200))
                }
                let files = d.files(), folder = NSFileProviderItemIdentifier("convfold:\(away.path)")
                _ = try files.children(of: NSFileProviderItemIdentifier("convdir:\((away.path as NSString).deletingLastPathComponent)"))
                try await looks()
                #expect(asked.all.isEmpty, "seen in a list, not opened")

                #expect(throws: MappedFileProviderError.self) { try files.children(of: folder) }
                try await looks()
                #expect(asked.all == [away.url.lastPathComponent])
                try await looks()
                #expect(asked.all.count == 1)

                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: whole, to: away.url)
                FilesCopyKeeper.shared.open(area: d.area, areaId: areaId, containerURL: d.group)
                FilesCopyKeeper.shared.changed(everything: true)
                await FilesCopyKeeper.shared.drainForTesting()
                #expect(try files.children(of: folder).map(\.name) == [ConversationFileFormat.jsonlFileName])
            }
        }

        // MARK: Keys

        @Test @MainActor
        func `a model edited in Files keeps its key in the Keychain and the key stays with its server`() async throws {
            try await with("files-model-key") { d in
                try await d.launch()
                let url = try d.addModel("m1")
                try d.secrets.writeModelSecret(ModelSecret(token: "canary-key", boundEndpointOrigin: "https://api.example.com"), for: "m1")
                await d.quit()
                try await d.launch()
                await d.quit()
                let files = d.files()
                let mirror = try #require(files.urlForItem(withPersistentIdentifier: NSFileProviderItemIdentifier("cmodel:m1.fdmodel")))
                try files.startProvidingItem(at: mirror)
                var model = try d.model(mirror)
                model.endpoint = "https://elsewhere.example.org/v1/chat/completions"
                try model.encode().write(to: mirror)
                try files.itemChanged(at: mirror)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try d.model(url).endpoint == model.endpoint)
                #expect(try d.model(url).hasSecret == true)
                let secret = try #require(d.secrets.readModelSecret(for: "m1"))
                #expect(secret.token == "canary-key" && secret.boundEndpointOrigin == "https://api.example.com")
                for case let file as URL in FileManager.default.enumerator(at: d.group, includingPropertiesForKeys: nil)! where !file.hasDirectoryPath {
                    #expect(try Data(contentsOf: file).range(of: Data("canary".utf8)) == nil, "\(file.lastPathComponent)")
                }
            }
        }

        @Test @MainActor
        func `a model list address changed in Files is not trusted for a key kept by an older version`() async throws {
            try await with("files-model-list-key") { d in
                try await d.launch()
                let url = try d.addModel("m1")
                await d.quit()
                try await d.launch()
                await d.quit()
                // Kept before the server of the list was: the change waits, and FlowDown has not loaded the model since.
                try d.secrets.writeModelSecret(ModelSecret(token: "canary-key", boundEndpointOrigin: "https://api.example.com"), for: "m1")
                let files = d.files()
                let mirror = try #require(files.urlForItem(withPersistentIdentifier: Self.modelId("m1")))
                try files.startProvidingItem(at: mirror)
                var model = try d.model(mirror)
                model.model_list_endpoint = "https://elsewhere.example.org/models"
                try model.encode().write(to: mirror)
                try files.itemChanged(at: mirror)
                try await d.launch()
                #expect(try d.model(url).model_list_endpoint == model.model_list_endpoint)
                let mismatch = try CloudModelSecretSanitizer.originMismatch(of: d.model(url), secret: d.secrets.readModelSecret(for: "m1"))
                #expect(mismatch?.address == .modelList && mismatch?.actualOrigin == "https://elsewhere.example.org")
            }
        }

        @Test @MainActor
        func `a model edited in Files goes on with the key that only this device keeps`() async throws {
            try await with("files-model-own-key") { d in
                try await d.launch()
                let url = try d.addModel("m1")
                try d.secrets.writeModelSecret(ModelSecret(token: "canary-other"), for: "m1")
                var own = try d.model(url)
                own.token = "canary-own"
                #expect(try d.secrets.keepModelSecretBesideAnother(of: own))
                await d.quit()
                try await d.launch()
                await d.quit()
                let files = d.files()
                let mirror = try #require(files.urlForItem(withPersistentIdentifier: Self.modelId("m1")))
                try files.startProvidingItem(at: mirror)
                var model = try d.model(mirror)
                model.comment = "Changed in Files"
                try model.encode().write(to: mirror)
                try files.itemChanged(at: mirror)
                try await d.launch()
                #expect(try d.model(url).comment == "Changed in Files")
                #expect(try d.secrets.readModelSecret(for: d.model(url))?.token == "canary-own")
                #expect(d.secrets.readModelSecret(for: "m1")?.token == "canary-other")
            }
        }

        // MARK: Older And Newer

        private static func modelId(_ id: String) -> NSFileProviderItemIdentifier { NSFileProviderItemIdentifier("cmodel:\(id).fdmodel") }

        private static func change(_ url: URL, name: String, ms: Int64) throws {
            var model = try CloudModelFile.decode(from: Data(contentsOf: url))
            model.name = name
            model.modifiedMs = ms
            model.modified = Date(timeIntervalSince1970: Double(ms) / 1000)
            try model.encode().write(to: url)
        }

        @Test @MainActor
        func `a delete of a model that is not downloaded waits and spares one changed later`() async throws {
            try await with("files-model-away") { d in
                try await d.launch()
                let changed = try d.addModel("m1"), quiet = try d.addModel("m2")
                await d.quit()
                try await d.launch()
                await d.quit()
                for id in ["m1", "m2"] { _ = try d.files().deleteItem(withIdentifier: Self.modelId(id)) }
                try Self.change(changed, name: "Changed later", ms: Self.nowMs + 60000)
                var kept: [(URL, URL, URL)] = []
                for url in [changed, quiet] {
                    let aside = d.sandbox.folder.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: aside)
                    try kept.append((url, aside, DataAreaFixtures.placeholder(for: url)))
                }
                try await d.launch()
                #expect(d.requests.all().count == 2)
                for id in ["m1", "m2"] { #expect(!SmallFileStore.hasDeletionMarker(id: id, kind: .model, in: d.area)) }
                // Files goes on showing neither.
                #expect(try d.files().children(of: MappedRootKind.cloudModels.itemIdentifier).isEmpty)

                for (url, aside, placeholder) in kept {
                    try FileManager.default.removeItem(at: placeholder)
                    try FileManager.default.moveItem(at: aside, to: url)
                }
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try d.model(changed).name == "Changed later")
                #expect(!DataAreaFixtures.exists(quiet) && SmallFileStore.hasDeletionMarker(id: "m2", kind: .model, in: d.area))
                #expect(try d.files().children(of: MappedRootKind.cloudModels.itemIdentifier).count == 1)
            }
        }

        /// A model deleted for good, in the archive too, and its file.
        @MainActor
        private func deletedModel(_ d: Device) async throws -> URL {
            try await d.launch()
            let model = try d.addModel("m1")
            let source = d.sandbox.folder.appendingPathComponent("m1.fdmodel")
            try FileManager.default.copyItem(at: model, to: source)
            await d.quit()
            try await d.launch()
            await d.quit()
            _ = try d.files().deleteItem(withIdentifier: Self.modelId("m1"))
            try await d.launch()
            #expect(d.requests.all().isEmpty && !DataAreaFixtures.exists(model))
            await d.quit()
            return source
        }

        @Test @MainActor
        func `an import of a model carried out twice keeps what was changed in between`() async throws {
            try await with("files-model-twice") { d in
                let source = try await deletedModel(d)
                _ = try d.files().importDocument(at: source, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
                let request = try #require(d.requests.all().first)
                FilesRequestRunner.shared.setStepHookForTesting { step, _ in if step == .archived { throw CancellationError() } }
                try await d.launch()
                await d.quit()
                #expect(d.requests.all().count == 1)
                let url = SmallFileKind.model.fileURL(in: d.area, id: request.entryId)
                try Self.change(url, name: "Changed meanwhile", ms: Self.nowMs + 60000)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try d.model(url).name == "Changed meanwhile")
            }
        }

        @Test @MainActor
        func `a change made while an import comes back under a new name is for the new one`() async throws {
            try await with("files-pass-on") { d in
                let source = try await deletedModel(d)
                _ = try d.files().importDocument(at: source, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
                let request = try #require(d.requests.all().first)
                let requests = d.requests
                FilesRequestRunner.shared.setStepHookForTesting { step, done in
                    guard step == .archived, done.id == request.id else { return }
                    try requests.add(FilesRequest(areaId: done.areaId, createdMs: done.createdMs + 1, action: .renameModel, path: done.path, name: "Renamed meanwhile"))
                }
                try await d.launch()
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try d.model(SmallFileKind.model.fileURL(in: d.area, id: request.entryId)).name == "Renamed meanwhile")
            }
        }

        @Test @MainActor
        func `an edit after putting back a deleted conversation is in the one that came back`() async throws {
            try await with("files-back-edited") { d in
                try await d.launch()
                let item = try d.add(["a"])
                let source = d.sandbox.folder.appendingPathComponent("elsewhere.fdconv")
                try FileManager.default.copyItem(at: item.url, to: source)
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                try await d.launch()
                await d.quit()
                let deletedAt = try #require(d.deletedAt(item))
                guard case let .deletedAt(ms) = deletedAt else { return #expect(Bool(false)) }

                _ = try d.files().importDocument(at: source, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                let path = try #require(d.requests.all().first?.path)
                try write("in-files", after: "a", to: Item(id: item.id, path: path, url: item.url), in: d.files())
                #expect(d.requests.all().count == 2)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                let back = try #require(d.package(ofId: FilesConversationChange.restoredConversationId(oldId: item.id, deletedAtMs: ms)))
                let texts = try ConversationFileContents.parse(Data(contentsOf: ConversationPackage.jsonlURL(package: back))).lines
                #expect(texts.count == 2)
                #expect(try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: back)), as: UTF8.self).contains("in-files"))
                #expect(d.package(ofId: item.id) == nil)
            }
        }

        /// A conversation with `mine` written on here, and a friend's copy with `theirs` instead.
        @MainActor
        private func differing(_ d: Device) throws -> (here: Item, friend: URL) {
            let item = try d.add([]), friend = d.sandbox.folder.appendingPathComponent("friend.fdconv")
            try Self.append(Self.message("both", after: nil, ms: Self.base + 1), to: item)
            try FileManager.default.copyItem(at: item.url, to: friend)
            try Self.append(Self.message("mine", after: "both", ms: Self.base + 2), to: item)
            try Self.append(Self.message("theirs", after: "both", ms: Self.base + 3), to: Item(id: item.id, path: item.path, url: friend))
            return (item, friend)
        }

        @Test @MainActor
        func `a friend's copy that went on differently is a conversation of its own in Files at once, and in FlowDown the same one`() async throws {
            try await with("files-friend") { d in
                try await d.launch()
                let (item, friend) = try differing(d)
                await d.quit()
                try await d.launch()
                await d.quit()
                let before = try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url))

                let files = d.files()
                let copied = FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path)
                let entry = try files.importDocument(at: friend, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier).entry
                let path = try #require(d.requests.all().first?.path)
                #expect(path != item.path && entry.identifier == "convpkg:\(path)")
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: copied)) == before)
                let new = Item(id: "", path: path, url: d.area.conversationsURL.appendingPathComponent(path))
                try write("in-files", after: nil, to: new, in: files)
                _ = try files.renameItem(withIdentifier: item.fileId, toName: "Mine.fdconv")
                #expect(d.requests.all().count == 3)

                // It waits for iCloud while FlowDown looks at everything.
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.moveItem(at: item.url, to: aside)
                let placeholder = try DataAreaFixtures.placeholder(for: item.url)
                try await d.launch()
                #expect(d.requests.all().contains { $0.action == .importConversation })
                #expect(DataAreaFixtures.exists(FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(path)))
                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: aside, to: item.url)
                await d.settle()

                #expect(d.requests.all().isEmpty)
                #expect(FDConvStore.packages(root: d.area.conversationsURL).count == 2)
                let (here, there) = try (d.contents(item), d.contents(new))
                #expect(Self.title(here) == "Mine" && Self.title(there) == nil)
                #expect(here.lines.compactMap(\.id).prefix(2) == ["both", "mine"] && !here.lines.contains { $0.id == "theirs" })
                let texts = try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: new.url)), as: UTF8.self)
                #expect(there.lines.count == 3 && texts.contains("theirs") && !texts.contains("mine"))
                let id = try #require(there.header?.id)
                #expect(ConversationManager.shared.conversationExists(id))
            }
        }

        /// Files showed an error for it: its own conversation is gone, and the one it goes into instead is still in iCloud.
        @Test @MainActor
        func `an import for a conversation that is still in iCloud works in Files at once`() async throws {
            try await with("files-friend-in-icloud") { d in
                try await d.launch()
                let (item, friend) = try differing(d)
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().importDocument(at: friend, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                try await d.launch()
                let new = try #require(FDConvStore.packages(root: d.area.conversationsURL).first { $0.lastPathComponent != item.url.lastPathComponent })
                let path = try #require(FDConvStore.relativePath(ofPackage: new, root: d.area.conversationsURL))
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                try await d.launch()
                #expect(!DataAreaFixtures.exists(item.url) && d.deletedAt(item) != nil)
                await d.quit()

                // iCloud took it off this device.
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.moveItem(at: new, to: aside)
                let placeholder = try DataAreaFixtures.placeholder(for: new)
                try await d.launch()
                await d.quit()

                let entry = try d.files().importDocument(at: friend, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier).entry
                #expect(entry.identifier == "convpkg:\(path)")
                #expect(d.requests.all().map(\.action) == [.importConversation])

                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: aside, to: new)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(FDConvStore.packages(root: d.area.conversationsURL).map(\.lastPathComponent) == [new.lastPathComponent])
            }
        }

        @Test @MainActor
        func `an import into Files is written down before it is worked out where it goes`() async throws {
            try await with("files-friend-first") { d in
                try await d.launch()
                let (item, friend) = try differing(d)
                await d.quit()
                try await d.launch()
                await d.quit()

                // The look for a deletion marker does not end until something is written into this one.
                let marker = ConversationDeletion.markerURL(root: FilesCopy.conversationsURL(root: d.copy), conversationId: item.id)
                try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                try #require(mkfifo(marker.path, 0o600) == 0)
                let files = d.files()
                let importing = Task.detached { try files.importDocument(at: friend, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier).entry.identifier }
                for _ in 0 ..< 50 where d.requests.all().isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                #expect(d.requests.all().map(\.path) == [item.path])

                let end = try await Task.detached { try FileHandle(forWritingTo: marker) }.value
                try FileManager.default.removeItem(at: marker)
                try end.close()
                let identifier = try await importing.value
                #expect(d.requests.all().map { "convpkg:\($0.path)" } == [identifier])
            }
        }

        /// The copy Files shows is older than the archive: another device wrote on, or deleted.
        @Test(arguments: [true, false]) @MainActor
        func `where a friend's copy goes is told when it is carried out, and what was done in Files meanwhile stays with its conversation`(differsInArchive: Bool) async throws {
            try await with("files-friend-later") { d in
                try await d.launch()
                let (item, friend) = try differing(d)
                let jsonl = ConversationPackage.jsonlURL(package: item.url), whole = try Data(contentsOf: jsonl)
                let short = ConversationErasure.erase(ids: ["mine"], rev: Self.nowMs, in: whole)
                try (differsInArchive ? short : whole).write(to: jsonl)
                await d.quit()
                try await d.launch()
                await d.quit()

                let files = d.files()
                _ = try files.importDocument(at: friend, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                let path = try #require(d.requests.all().first?.path)
                #expect((path == item.path) == differsInArchive)
                let inFiles = Item(id: "", path: path, url: d.area.conversationsURL.appendingPathComponent(path))
                if differsInArchive {
                    _ = try files.renameItem(withIdentifier: inFiles.fileId, toName: "Mine.fdconv")
                    var other = ConversationFileContents.parse(whole)
                    other.lines[1] = try ConversationLine(encoding: Self.message("written elsewhere", after: "both", ms: Self.base + 2))
                    try other.serialized().write(to: jsonl)
                } else {
                    _ = try files.deleteItem(withIdentifier: inFiles.fileId)
                    try short.write(to: jsonl)
                }
                try await d.launch()

                let packages = FDConvStore.packages(root: d.area.conversationsURL)
                let here = try d.contents(item)
                #expect(DataAreaFixtures.exists(item.url) && d.deletedAt(item) == nil)
                #expect(!d.requests.all().contains { $0.action == .importConversation })
                if differsInArchive {
                    #expect(packages.count == 2 && Self.title(here) == "Mine")
                    #expect(!here.lines.contains { $0.id == "theirs" })
                    let new = try #require(packages.first { $0.lastPathComponent != item.url.lastPathComponent })
                    #expect(try Self.title(ConversationFileContents.parse(Data(contentsOf: ConversationPackage.jsonlURL(package: new)))) == nil)
                    let copied = FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path)
                    #expect(try !String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: copied)), as: UTF8.self).contains("theirs"))
                } else {
                    #expect(packages.count == 1 && here.lines.contains { $0.id == "theirs" })
                }
            }
        }

        // MARK: Damaged And Missing

        @Test @MainActor
        func `a damaged archive never costs a change and a damaged change is kept aside`() async throws {
            try await with("files-damaged") { d in
                try await d.launch()
                let edited = try d.add(["a"]), renamed = try d.add(["b"]), other = try d.add(["c"])
                await d.quit()
                try await d.launch()
                await d.quit()
                try write("in-files", after: "a", to: edited, in: d.files())
                let areaId = try #require(d.requests.all().first?.areaId)
                try d.requests.add(FilesRequest(areaId: areaId, createdMs: Self.nowMs, action: .renameConversation, path: renamed.path, name: "New"))
                let sound = try Data(contentsOf: ConversationPackage.jsonlURL(package: renamed.url))
                for item in [edited, renamed] { try Data("{\"type\":\"ses".utf8).write(to: ConversationPackage.jsonlURL(package: item.url)) }
                try d.requests.add(FilesRequest(areaId: areaId, createdMs: Self.nowMs, action: .editConversation, path: other.path, conversationId: other.id)) { payload in
                    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
                    try Data("not a line".utf8).write(to: ConversationPackage.jsonlURL(package: payload))
                }
                try await d.launch()
                #expect(try d.contents(edited).lines.contains { $0.id == "in-files" })
                // Not to be done now, and not dropped.
                #expect(d.requests.all().map(\.path) == [renamed.path])
                let unsaved = FileProviderBridgeContract.stateDirectoryURL(containerURL: d.group).appendingPathComponent(FileProviderBridgeContract.unsavedFolderName)
                let kept = try #require(FileManager.default.contentsOfDirectory(at: unsaved, includingPropertiesForKeys: nil).first)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: kept)) == Data("not a line".utf8))
                #expect(try d.contents(other).lines.contains { $0.id == "c" })

                try sound.write(to: ConversationPackage.jsonlURL(package: renamed.url))
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(renamed)) == "New")
            }
        }

        @Test @MainActor
        func `a rename of what is not there holds up no later change and ends`() async throws {
            try await with("files-missing") { d in
                try await d.launch()
                let edited = try d.add(["a"]), deleted = try d.add(["b"]), gone = try d.add(["c"]), away = try d.add(["d"])
                await d.quit()
                try await d.launch()
                await d.quit()
                for item in [edited, deleted, gone, away] { _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv") }
                try write("in-files", after: "a", to: edited, in: d.files())
                _ = try d.files().deleteItem(withIdentifier: deleted.fileId)
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.moveItem(at: away.url, to: aside)
                for item in [edited, deleted, gone] { try FileManager.default.removeItem(at: item.url) }
                try await d.launch()
                #expect(try d.contents(edited).lines.contains { $0.id == "in-files" })
                // Nothing says that the deleted one is gone for good, so its delete waits like the renames.
                #expect(Set(d.requests.all().filter { $0.action != .renameConversation }.map(\.path)) == [deleted.path])

                // It was only on its way.
                try FileManager.default.moveItem(at: aside, to: away.url)
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(try Self.title(d.contents(edited)) == "New")
                #expect(try Self.title(d.contents(away)) == "New")
                #expect(Set(d.requests.all().map(\.path)) == [gone.path, deleted.path])

                try await aWeekLater(d)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(throws: (any Error).self) { try d.files().entry(for: gone.fileId) }
            }
        }

        /// What waits for its item has done so for longer than it is kept.
        @MainActor
        private func aWeekLater(_ d: Device) async throws {
            for var old in d.requests.all() {
                old.createdMs -= 8 * 86_400_000
                try d.requests.update(old)
            }
            // A round that began before has read the young requests, and would put them off again.
            await FilesRequestRunner.shared.run()
            for old in d.requests.all() { FilesRequestRunner.shared.setTriedForTesting(old.id) }
        }

        @Test @MainActor
        func `a delete waits for a conversation that is not there yet and ends after a week`() async throws {
            try await with("files-delete-missing") { d in
                try await d.launch()
                let coming = try d.add(["a"]), gone = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                for item in [coming, gone] { _ = try d.files().deleteItem(withIdentifier: item.fileId) }
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.moveItem(at: coming.url, to: aside)
                try FileManager.default.removeItem(at: gone.url)
                // As after signing in again: the files come one by one.
                try await d.launch()
                #expect(Set(d.requests.all().map(\.path)) == [coming.path, gone.path])
                #expect(d.deletedAt(coming) == nil)

                try FileManager.default.moveItem(at: aside, to: coming.url)
                // Before it is carried out, Files does not show it again either.
                FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
                await d.settle()
                #expect(DataAreaFixtures.exists(coming.url))
                #expect(!d.files().workingSet().entries.contains { $0.identifier == coming.fileId.rawValue })
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(d.requests.all().map(\.path) == [gone.path])
                #expect(!DataAreaFixtures.exists(coming.url) && d.deletedAt(coming) != nil)

                try await aWeekLater(d)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(d.deletedAt(gone) == nil)
            }
        }

        @Test @MainActor
        func `a delete waits for a model that is not there yet and spares one changed later`() async throws {
            try await with("files-model-missing") { d in
                try await d.launch()
                let changed = try d.addModel("m1"), quiet = try d.addModel("m2"), gone = try d.addModel("m3")
                await d.quit()
                try await d.launch()
                await d.quit()
                for id in ["m1", "m2", "m3"] { _ = try d.files().deleteItem(withIdentifier: Self.modelId(id)) }
                try Self.change(changed, name: "Changed later", ms: Self.nowMs + 60000)
                let aside = d.sandbox.folder
                for url in [changed, quiet] { try FileManager.default.moveItem(at: url, to: aside.appendingPathComponent(url.lastPathComponent)) }
                try FileManager.default.removeItem(at: gone)
                try await d.launch()
                #expect(d.requests.all().count == 3)
                for id in ["m1", "m2", "m3"] { #expect(!SmallFileStore.hasDeletionMarker(id: id, kind: .model, in: d.area)) }

                for url in [changed, quiet] { try FileManager.default.moveItem(at: aside.appendingPathComponent(url.lastPathComponent), to: url) }
                await d.settle()
                #expect(d.requests.all().map(\.path) == [gone.lastPathComponent])
                #expect(try d.model(changed).name == "Changed later")
                #expect(!DataAreaFixtures.exists(quiet) && SmallFileStore.hasDeletionMarker(id: "m2", kind: .model, in: d.area))
                #expect(try d.files().children(of: MappedRootKind.cloudModels.itemIdentifier).map(\.name) == ["Changed later.fdmodel"])

                try await aWeekLater(d)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(!SmallFileStore.hasDeletionMarker(id: "m3", kind: .model, in: d.area))
            }
        }

        @Test @MainActor
        func `an edit and a rename wait while the deletion marker cannot be read`() async throws {
            try await with("files-marker-unreadable") { d in
                try await d.launch()
                let edited = try d.add(["a"]), renamed = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                try write("in-files", after: "a", to: edited, in: d.files())
                _ = try d.files().renameItem(withIdentifier: renamed.fileId, toName: "New.fdconv")
                var markers: [URL] = []
                for item in [edited, renamed] {
                    try FileManager.default.moveItem(at: item.url, to: d.sandbox.folder.appendingPathComponent(item.id))
                    let marker = ConversationDeletion.markerURL(root: d.area.conversationsURL, conversationId: item.id)
                    try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("{}".utf8).write(to: marker)
                    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: marker.path)
                    markers.append(marker)
                }
                defer { for marker in markers { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: marker.path) } }
                try await d.launch()
                #expect(Set(d.requests.all().map(\.path)) == [edited.path, renamed.path])

                for item in [edited, renamed] {
                    try FileManager.default.removeItem(at: ConversationDeletion.markerURL(root: d.area.conversationsURL, conversationId: item.id))
                    try FileManager.default.moveItem(at: d.sandbox.folder.appendingPathComponent(item.id), to: item.url)
                }
                await d.quit()
                try await d.launch()
                for request in d.requests.all() { FilesRequestRunner.shared.setTriedForTesting(request.id) }
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try d.contents(edited).lines.contains { $0.id == "in-files" })
                #expect(try Self.title(d.contents(renamed)) == "New")
            }
        }

        @Test @MainActor
        func `a rename made in Files after one in FlowDown is for the same conversation`() async throws {
            try await with("files-pending-id") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                // As the app names one whose id it does not know yet.
                let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: d.group)
                try FileProviderTitleSnapshot(updatedAtMs: Self.nowMs, entries: [
                    item.path: .init(id: "fdconv-pending:\(item.path)", title: "In FlowDown", creationMs: Self.base, modifiedMs: Self.base),
                ]).write(to: titlesURL)
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "In Files.fdconv")
                #expect(d.requests.all().allSatisfy { $0.conversationId?.hasPrefix("fdconv-pending") != true })
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(item)) == "In Files")

                // One that was written by the version before.
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                var request = try #require(d.requests.all().first)
                request.conversationId = "fdconv-pending:\(item.path)"
                try d.requests.update(request)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(!DataAreaFixtures.exists(item.url) && d.deletedAt(item) != nil)
            }
        }

        @Test @MainActor
        func `changes wait while it cannot be told whose they are and those of another account go at every opening`() async throws {
            try await with("files-identity") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                let identity = FilesAreaIdentity.fileURL(local: d.sandbox.directories.local)
                #expect(FileManager.default.fileExists(atPath: identity.path))
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: identity.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: identity.path) }
                try await d.launch()
                #expect(d.requests.all().count == 1)
                #expect(!FileManager.default.fileExists(atPath: d.copy.path))
                await d.quit()

                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: identity.path)
                // Left behind by an app that was stopped before it could drop them.
                try d.requests.add(FilesRequest(areaId: "another", createdMs: Self.nowMs, action: .deleteConversation, path: item.path, conversationId: item.id))
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(item)) == "New")
            }
        }

        // MARK: Before The Data Goes

        /// Another process gets hold of the conversation's file, as iCloud can, once the runner has read whose it is and is
        /// about to wait for it on the conversation's queue; until that queue is free again. Whether it was held up at first
        /// and free in the end.
        private func holding(_ item: Item, while work: @Sendable () async throws -> Void) async throws -> (wasHeldUp: Bool, isFree: Bool) {
            let file = ConversationPackage.jsonlURL(package: item.url)
            let isHeld = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let hasBegun = OSAllocatedUnfairLock(initialState: false)
            FilesRequestRunner.shared.setStepHookForTesting { step, _ in
                guard step == .begun else { return }
                // A check of the account starts the round again, and only one holder is let go.
                let isFirst = hasBegun.withLock { begun in
                    defer { begun = true }
                    return !begun
                }
                guard isFirst else { return }
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == file.lastPathComponent else { return }
                    DataAreaFiles.accessProbe = nil
                    Thread.detachNewThread {
                        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: nil) { _ in
                            isHeld.signal()
                            release.wait()
                        }
                    }
                    // It is next in line before this access ends.
                    Thread.sleep(forTimeInterval: 0.3)
                }
            }
            defer {
                DataAreaFiles.accessProbe = nil
                FilesRequestRunner.shared.setStepHookForTesting(nil)
            }
            let watcher = Task.detached { () -> (Bool, Bool) in
                defer { release.signal() }
                func isFree(within seconds: Double) async -> Bool {
                    let ran = DispatchSemaphore(value: 0)
                    DataAreaQueue.conversation(item.id).enqueue { ran.signal() }
                    return await withCheckedContinuation { continuation in
                        DispatchQueue.global().async { continuation.resume(returning: ran.wait(timeout: .now() + seconds) == .success) }
                    }
                }
                let began = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { continuation.resume(returning: isHeld.wait(timeout: .now() + 10) == .success) }
                }
                try? await Task.sleep(for: .seconds(1))
                let wasHeldUp = await !isFree(within: 1) && began
                return await (wasHeldUp, isFree(within: 25))
            }
            do { try await work() } catch {
                _ = await watcher.value
                throw error
            }
            return await watcher.value
        }

        @Test @MainActor
        func `turning sync off goes on while another process holds the file a change is for`() async throws {
            try await with("files-held-switch") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                try await openWaiting(d)
                let held = try await holding(item) { _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false) }
                #expect(held.wasHeldUp && held.isFree)
                if let area = FDConvDataArea.activeArea { d.sandbox.track(area) }
                #expect(FDConvDataArea.activeArea?.kind == .local)
                // It did not fail: it is made when sync is on again.
                #expect(d.requests.all().map(\.path) == [item.path])
                #expect(try Self.title(d.contents(item)) != "New")

                SyncSettings.setSyncEnabled(true)
                await d.quit()
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(item)) == "New")
            }
        }

        @Test(arguments: [FilesRequest.Action.renameConversation, .deleteConversation]) @MainActor
        func `erasing all data goes on while another process holds the file a change is for`(action: FilesRequest.Action) async throws {
            try await with("files-held-erase") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                if action.isDelete { _ = try d.files().deleteItem(withIdentifier: item.fileId) } else {
                    _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "Never.fdconv")
                }
                try await openWaiting(d)
                let held = try await holding(item) {
                    let run = Task.detached { await FilesRequestRunner.shared.run() }
                    try await Task.sleep(for: .seconds(4))
                    try await DataMaintenance.eraseAllData()
                    await run.value
                }
                #expect(held.wasHeldUp && held.isFree)
                #expect(d.requests.all().isEmpty)
                #expect(!DataAreaFixtures.exists(item.url))
            }
        }

        @Test @MainActor
        func `a pass in the background brings sync up to date before changes from Files`() async throws {
            try await with("files-background") { d in
                try await d.launch()
                let asked = OSAllocatedUnfairLock(initialState: 0)
                let called = OSAllocatedUnfairLock<(asked: Int, limit: TimeInterval)?>(initialState: nil)
                let performer = LiveBackgroundSyncPerformer { limit in
                    let count = asked.withLock { $0 }
                    called.withLock { $0 = (count, limit) }
                }
                @MainActor func pass(_ timeout: TimeInterval) async -> (asked: Int, limit: TimeInterval)? {
                    asked.withLock { $0 = 0 }
                    called.withLock { $0 = nil }
                    var configuration = BackgroundSyncCoordinator.Configuration()
                    configuration.refreshTimeout = timeout
                    _ = await performer.performRefreshPass(configuration: configuration) {
                        asked.withLock { $0 += 1 }
                        return false
                    }
                    return called.withLock { $0 }
                }
                let whole = try #require(await pass(18))
                // The pass asks whether to stop after each of its steps.
                #expect(whole.asked >= 4 && whole.limit == 5)
                // Only what sync left, and nothing when that is too little.
                #expect(try #require(await pass(4)).limit <= 3)
                #expect(await pass(1.5) == nil)
            }
        }

        // MARK: Names

        @Test @MainActor
        func `one that is not downloaded has the same date for a title in Files as in FlowDown`() async throws {
            try await with("files-date-title") { d in
                try await d.launch()
                let item = try d.add(["a"])
                let kept = d.sandbox.folder.appendingPathComponent("kept.fdconv")
                try FileManager.default.moveItem(at: item.url, to: kept)
                let placeholder = try DataAreaFixtures.placeholder(for: item.url)
                await d.quit()
                try await d.launch()
                await ConversationManager.finishFileProviderTitles()
                let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: d.group)
                let published = try #require(FileProviderTitleSnapshot.read(from: titlesURL)?.entries[item.path])
                #expect(published.isDate == true)
                let listed = try #require(ConversationManager.shared.conversations.value.values.first)
                #expect(published.title == listed.title)
                let shown = try d.files().entry(for: item.fileId).name
                #expect(shown.replacingOccurrences(of: "\u{2236}", with: ":") == listed.title + ".fdconv")

                // Renamed in Files, only the name counts. Its own title takes the date's place once it is here.
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                #expect(try d.files().entry(for: item.fileId).name == "New.fdconv")
                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: kept, to: item.url)
                await d.quit()
                try await d.launch()
                #expect(try Self.title(d.contents(item)) == "New")
                #expect(try !String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)), as: UTF8.self).contains(listed.title))
                await ConversationManager.finishFileProviderTitles()
                #expect(try d.files().entry(for: item.fileId).name == "New.fdconv")
            }
        }

        @Test @MainActor
        func `erasing the data takes the titles too`() async throws {
            try await with("files-erase-titles") { d in
                try await d.launch()
                try d.add(["a"])
                await d.quit()
                try await d.launch()
                await ConversationManager.finishFileProviderTitles()
                let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: d.group)
                #expect(FileManager.default.fileExists(atPath: titlesURL.path))
                await FilesRequestRunner.shared.wipe()
                #expect(!FileManager.default.fileExists(atPath: titlesURL.path))
                FilesCopyKeeper.shared.resume()
            }
        }

        // MARK: At The Same Time

        @Test @MainActor
        func `what is written while a delete from Files is on its way keeps the conversation`() async throws {
            try await with("files-delete-race") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                let isWriting = OSAllocatedUnfairLock(initialState: false)
                // Opening the data wakes the delete at once. It is held until the app's write is on the queue.
                FilesRequestRunner.shared.setStepHookForTesting { step, _ in
                    while step == .begun, !isWriting.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.01) }
                }
                try await d.openData()
                let (jsonl, ms) = (ConversationPackage.jsonlURL(package: item.url), Self.nowMs + 60000)
                let entry = Self.message("later", after: "a", ms: ms)
                // The app writes on the conversation's queue, and the delete is behind it.
                DataAreaQueue.conversation(item.id).enqueue {
                    isWriting.withLock { $0 = true }
                    Thread.sleep(forTimeInterval: 1)
                    try? ConversationFileWriter.appending(entry, to: Data(contentsOf: jsonl)).write(to: jsonl)
                }
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try d.contents(item).lines.contains { $0.id == "later" })
                #expect(d.deletedAt(item) == nil)
            }
        }

        @Test @MainActor
        func `an old delete from Files spares the conversation put back after a delete in the app`() async throws {
            try await with("files-delete-restored") { d in
                try await d.launch()
                let item = try d.add(["a"])
                let source = d.sandbox.folder.appendingPathComponent("elsewhere.fdconv")
                try FileManager.default.copyItem(at: item.url, to: source)
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: item.fileId)
                try ConversationDeletion.delete(conversationId: item.id, package: item.url, root: d.area.conversationsURL, deletedAt: Self.nowMs + 1000)
                let step = try FilesConversationChange.importPackage(source, root: d.area.conversationsURL) { try $1($0) }
                guard case let .imported(back) = step else { return #expect(Bool(false)) }
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(DataAreaFixtures.exists(back.package) && ConversationManager.shared.conversations.value[back.conversationId] != nil)
            }
        }

        @Test @MainActor
        func `a switch that goes on without a slow change leaves it whole and waiting`() async throws {
            try await with("files-slow-switch") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
                try await d.openData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                await FilesRequestRunner.shared.run()
                let isHeld = DispatchSemaphore(value: 0)
                DataAreaQueue.conversation(item.id).enqueue { isHeld.wait() }
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                // As the switch does: no other run begins until it is over.
                try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    await FilesRequestRunner.shared.run(whileSwitching: true, waitingAtMost: 0.5)
                    isHeld.signal()
                    await DataAreaQueue.drainAllQueues()
                    try await Task.sleep(for: .milliseconds(300))
                    let (count, title) = try await MainActor.run { try (d.requests.all().count, Self.title(d.contents(item))) }
                    #expect(count == 1)
                    #expect(title != "New")
                }
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try Self.title(d.contents(item)) == "New")
            }
        }

        @Test @MainActor
        func `a wipe does not wait for ever and what was held up changes nothing after it`() async throws {
            try await with("files-slow-wipe") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "Never.fdconv")
                FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
                try await d.openData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                await FilesRequestRunner.shared.run()
                let isHeld = DispatchSemaphore(value: 0)
                DataAreaQueue.conversation(item.id).enqueue { isHeld.wait() }
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                let run = Task.detached { await FilesRequestRunner.shared.run() }
                try await Task.sleep(for: .milliseconds(300))
                let start = Date()
                await FilesRequestRunner.shared.wipe(waitingAtMost: 0.5)
                #expect(Date().timeIntervalSince(start) < 5)
                #expect(d.requests.all().isEmpty && !FileManager.default.fileExists(atPath: d.copy.path))
                isHeld.signal()
                await run.value
                await DataAreaQueue.drainAllQueues()
                #expect(try Self.title(d.contents(item)) != "Never")
                #expect(!FileManager.default.fileExists(atPath: d.copy.path))
                FilesCopyKeeper.shared.resume()
                await d.settle()
                #expect(FilesCopyState.read(root: d.copy)?.isComplete == true)
            }
        }

        // MARK: What Is Left Behind

        /// The app runs again with a change from Files waiting, and nothing of it was carried out yet.
        @MainActor
        private func openWaiting(_ d: Device) async throws {
            FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
            try await d.openData()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
            await FilesRequestRunner.shared.run()
        }

        @Test @MainActor
        func `a delete goes past a rename that fails on a damaged file and one without an id ends`() async throws {
            try await with("files-delete-damaged") { d in
                try await d.launch()
                let known = try d.add(["a"]), unknown = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                let files = d.files()
                _ = try files.renameItem(withIdentifier: known.fileId, toName: "New.fdconv")
                let areaId = try #require(d.requests.all().first?.areaId)
                var rename = try #require(d.requests.all().first)
                // As one of a conversation Files knew no id of.
                rename.conversationId = nil
                try d.requests.update(rename)
                for item in [known, unknown] { try Data("{\"type\":\"ses".utf8).write(to: ConversationPackage.jsonlURL(package: item.url)) }
                try await d.launch()
                #expect(d.requests.all().map(\.action) == [.renameConversation])
                try d.requests.add(FilesRequest(areaId: areaId, createdMs: Self.nowMs, action: .deleteConversation, path: known.path, conversationId: known.id))
                try d.requests.add(FilesRequest(areaId: areaId, createdMs: Self.nowMs, action: .deleteConversation, path: unknown.path))
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(!DataAreaFixtures.exists(known.url) && d.deletedAt(known) != nil)
                #expect(DataAreaFixtures.exists(unknown.url))
            }
        }

        @Test @MainActor
        func `nothing of one account is written once another one is signed in`() async throws {
            try await with("files-account-changed") { d in
                try await d.launch()
                let item = try d.add(["a"]), other = try d.add(["b"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                _ = try d.files().deleteItem(withIdentifier: other.fileId)
                try await openWaiting(d)
                let bytes = try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url))
                @MainActor func expectUntouched(_ sourceLocation: SourceLocation = #_sourceLocation) throws {
                    #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)) == bytes, sourceLocation: sourceLocation)
                    #expect(DataAreaFixtures.exists(other.url) && d.deletedAt(other) == nil, sourceLocation: sourceLocation)
                }
                // Before the app hears of it.
                d.token.withLock { $0 = DataAreaSandbox.tokenB }
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await FilesRequestRunner.shared.run()
                #expect(d.requests.all().count == 2)
                try expectUntouched()

                // While one is under way.
                d.token.withLock { $0 = DataAreaSandbox.tokenA }
                let isHeld = DispatchSemaphore(value: 0)
                DataAreaQueue.conversation(item.id).enqueue { isHeld.wait() }
                let run = Task.detached { await FilesRequestRunner.shared.run() }
                try await Task.sleep(for: .milliseconds(300))
                d.token.withLock { $0 = DataAreaSandbox.tokenB }
                let change = Task.detached { await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange() }
                try await Task.sleep(for: .milliseconds(300))
                isHeld.signal()
                await run.value
                await change.value
                try expectUntouched()
                #expect(FDConvDataArea.activeArea?.rootURL.path.contains("containerB") == true)
            }
        }

        @Test @MainActor
        func `an import that got in just before a switch is not made again`() async throws {
            try await with("files-import-switch") { d in
                try await d.launch()
                await d.quit()
                let id = DataAreaFixtures.newId()
                let source = try DataAreaFixtures.package(id: id, entries: ["i"], root: d.sandbox.folder.appendingPathComponent("elsewhere"))
                _ = try d.files().importDocument(at: source, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
                try await openWaiting(d)
                // Taken back while the import is written.
                let isHeld = DispatchSemaphore(value: 0)
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                FilesRequestRunner.shared.setAfterWriteForTesting { isHeld.wait() }
                let deletedAt = Self.nowMs + 1000
                try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    await FilesRequestRunner.shared.run(whileSwitching: true, waitingAtMost: 1)
                    FilesRequestRunner.shared.setAfterWriteForTesting(nil)
                    isHeld.signal()
                    try await Task.sleep(for: .milliseconds(500))
                    // The person deletes it before sync is on again.
                    try await MainActor.run {
                        let package = try #require(d.package(ofId: id))
                        try ConversationDeletion.delete(conversationId: id, package: package, root: d.area.conversationsURL, deletedAt: deletedAt)
                    }
                }
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(d.package(ofId: id) == nil)
                #expect(d.package(ofId: FilesConversationChange.restoredConversationId(oldId: id, deletedAtMs: deletedAt)) == nil)
            }
        }

        @Test @MainActor
        func `an edit stopped before it is written leaves the delete it undoes`() async throws {
            try await with("files-edit-stopped") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                try write("in-files", after: "a", to: item, in: d.files())
                try ConversationDeletion.delete(conversationId: item.id, package: item.url, root: d.area.conversationsURL, deletedAt: Self.base + 1000)
                let request = try #require(d.requests.all().first)
                let payload = d.requests.payloadURL(of: request)
                // Stopped at each moment it may be.
                var asked = 0, stopAt = 1
                while stopAt < 5 {
                    asked = 0
                    let outcome = try? FilesRequestArchive.carryOut(request, payload: payload, in: d.area, secretStore: d.secrets) {
                        asked += 1
                        if asked == stopAt { throw CancellationError() }
                    }
                    guard outcome == nil else { break }
                    #expect(d.deletedAt(item) != nil && !DataAreaFixtures.exists(item.url))
                    stopAt += 1
                }
                #expect(stopAt == 2)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(try d.contents(item).lines.contains { $0.id == "in-files" })
                #expect(d.deletedAt(item) == nil)
            }
        }

        @Test @MainActor
        func `a damaged change stays until it can be kept aside`() async throws {
            try await with("files-keep-fails") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                let areaId = try #require(FilesCopyState.read(root: d.copy)?.areaId)
                let request = try d.requests.add(FilesRequest(areaId: areaId, createdMs: Self.nowMs, action: .editConversation, path: item.path, conversationId: item.id)) { payload in
                    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
                    try Data("not a line".utf8).write(to: ConversationPackage.jsonlURL(package: payload))
                }
                // No folder can be made there.
                let unsaved = FileProviderBridgeContract.stateDirectoryURL(containerURL: d.group).appendingPathComponent(FileProviderBridgeContract.unsavedFolderName)
                try Data().write(to: unsaved)
                try await d.launch()
                #expect(d.requests.all().map(\.id) == [request.id])
                try FileManager.default.removeItem(at: unsaved)
                FilesRequestRunner.shared.setTriedForTesting(request.id)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: unsaved.path).count == 1)
            }
        }

        @Test @MainActor
        func `erasing data that is read only drops no change from Files`() async throws {
            try await with("files-erase-read-only") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                await d.quit()
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "New.fdconv")
                try Data("{\"version\":99}".utf8).write(to: d.area.formatURL)
                try await openWaiting(d)
                guard case .readOnly = d.area.access else { return #expect(Bool(false), "the data is not read only") }
                await #expect(throws: DataAreaError.self) { try await DataMaintenance.eraseAllData() }
                #expect(d.requests.all().count == 1)
                #expect(FileManager.default.fileExists(atPath: d.copy.path))
                #expect(DataAreaFixtures.exists(item.url))
            }
        }

        @Test @MainActor
        func `conversation files requests carry out CRUD in iCloud, protect FilesCopy while pending, and drain cleanly`() async throws {
            try await with("files-conv-user-files") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                #expect(FilesCopyState.read(root: d.copy)?.isComplete == true)

                let files = d.files()
                let folderID = MappedItemID.conversationFolder(item.path).itemIdentifier
                let srcFile = d.sandbox.folder.appendingPathComponent("notes.txt")
                try Data("first-version".utf8).write(to: srcFile)

                // Import file + create subdir + move + edit in Files while copy keeper is active.
                let imported = try files.importDocument(at: srcFile, toParentItemIdentifier: folderID).entry
                #expect(imported.itemIdentifier == MappedItemID.conversationUserFile(package: item.path, subpath: "notes.txt").itemIdentifier)
                let subDir = try files.createDirectory(withName: "Reports", inParentItemIdentifier: folderID).entry
                let moved = try files.reparentItem(
                    withIdentifier: imported.itemIdentifier,
                    toParentItemWithIdentifier: subDir.itemIdentifier,
                    newName: "Notes.TXT",
                ).entry
                #expect(moved.itemIdentifier == MappedItemID.conversationUserFile(package: item.path, subpath: "Reports/Notes.TXT").itemIdentifier)

                // While requests are still pending, FilesCopyKeeper MUST NOT wipe the newly written user files from FilesCopy!
                let copyUserFile = ConversationPackage.filesURL(
                    package: FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path, isDirectory: true),
                ).appendingPathComponent("Reports/Notes.TXT")
                #expect(try Data(contentsOf: copyUserFile) == Data("first-version".utf8))
                FilesCopyKeeper.shared.changed(everything: true)
                await FilesCopyKeeper.shared.drainForTesting()
                #expect(try Data(contentsOf: copyUserFile) == Data("first-version".utf8), "FilesCopyKeeper must protect pending conversation file mutations")

                // Drain pending requests into the iCloud archive.
                let drained = await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 5)
                #expect(drained == true)
                #expect(d.requests.all().isEmpty)
                let archiveFile = ConversationPackage.filesURL(package: item.url).appendingPathComponent("Reports/Notes.TXT")
                #expect(try Data(contentsOf: archiveFile) == Data("first-version".utf8))

                // Case-only rename + in-place edit + delete in Files -> carried out in archive.
                let mirrorURL = try #require(files.urlForItem(withPersistentIdentifier: moved.itemIdentifier))
                try files.startProvidingItem(at: mirrorURL)
                try Data("edited-version".utf8).write(to: mirrorURL)
                try files.itemChanged(at: mirrorURL)
                let caseRenamed = try files.renameItem(withIdentifier: moved.itemIdentifier, toName: "notes.txt").entry
                #expect(caseRenamed.itemIdentifier == MappedItemID.conversationUserFile(package: item.path, subpath: "Reports/notes.txt").itemIdentifier)
                await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 5)
                let reportsDir = ConversationPackage.filesURL(package: item.url).appendingPathComponent("Reports", isDirectory: true)
                let reportNames = try FileManager.default.contentsOfDirectory(atPath: reportsDir.path)
                #expect(reportNames == ["notes.txt"])
                let renamedArchiveFile = reportsDir.appendingPathComponent("notes.txt")
                #expect(try Data(contentsOf: renamedArchiveFile) == Data("edited-version".utf8))

                // An in-place archive update inside `files/` changes the package stamp so FilesCopyKeeper refreshes FilesCopy.
                try Data("remote-in-place-update".utf8).write(to: renamedArchiveFile, options: .atomic)
                FilesCopyKeeper.shared.changed(everything: true)
                await FilesCopyKeeper.shared.finishNow()
                let renamedCopyFile = ConversationPackage.filesURL(
                    package: FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path, isDirectory: true),
                ).appendingPathComponent("Reports/notes.txt")
                #expect(try Data(contentsOf: renamedCopyFile) == Data("remote-in-place-update".utf8))

                // Deleting a subfile must NOT delete the conversation and keeps FilesCopy protected until carried out!
                _ = try files.deleteItem(withIdentifier: caseRenamed.itemIdentifier)
                #expect(d.requests.all().count == 1)
                #expect(d.requests.all()[0].action == .deleteConversationFile && !d.requests.all()[0].action.isDelete)
                FilesCopyKeeper.shared.changed(conversations: [item.path])
                await FilesCopyKeeper.shared.drainForTesting()
                #expect(!DataAreaFixtures.exists(ConversationPackage.filesURL(
                    package: FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(item.path, isDirectory: true),
                ).appendingPathComponent("Reports/notes.txt")))

                await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 5)
                #expect(d.requests.all().isEmpty)
                #expect(DataAreaFixtures.exists(item.url), "conversation package stays intact after deleting user subfile")
                #expect(!DataAreaFixtures.exists(renamedArchiveFile))
            }
        }

        @Test @MainActor
        func `conversation file requests survive crash replay, reject account mismatch, and keepAside uses subfile leaf name`() async throws {
            try await with("files-conv-user-crash-and-hopeless") { d in
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                try await d.launch()
                #expect(FilesCopyState.read(root: d.copy)?.isComplete == true)
                let areaId = try #require(FilesCopyState.read(root: d.copy)?.areaId)

                // Crash at every FilesRequestRunner.Step and verify idempotent completion.
                for stopStep in FilesRequestRunner.Step.allCases {
                    let fileName = "step-\(stopStep).txt"
                    let src = d.sandbox.folder.appendingPathComponent(fileName)
                    try Data("payload-\(stopStep)".utf8).write(to: src)
                    _ = try d.files().importDocument(at: src, toParentItemIdentifier: MappedItemID.conversationFolder(item.path).itemIdentifier)
                    FilesRequestRunner.shared.setStepHookForTesting { step, _ in
                        if step == stopStep { throw CancellationError() }
                    }
                    await FilesRequestRunner.shared.run()
                    FilesRequestRunner.shared.setStepHookForTesting(nil)
                    await FilesRequestRunner.shared.run()
                    #expect(d.requests.all().isEmpty)
                    #expect(try Data(contentsOf: ConversationPackage.filesURL(package: item.url).appendingPathComponent(fileName)) == Data("payload-\(stopStep)".utf8))
                }

                // Stale request for another account's areaId is ignored and never writes to current archive.
                let wrongAccountReq = try d.requests.add(FilesRequest(
                    areaId: "other-account-area",
                    createdMs: Self.nowMs,
                    action: .createConversationDirectory,
                    path: item.path,
                    conversationId: item.id,
                    subpath: "ShouldNotExist",
                ))
                await FilesRequestRunner.shared.run()
                #expect(!DataAreaFixtures.exists(ConversationPackage.filesURL(package: item.url).appendingPathComponent("ShouldNotExist")))
                try? d.requests.remove(wrongAccountReq)

                // Hopeless writeConversationFile (invalid top-level conversation.jsonl subpath) is kept aside under leaf name, NOT .fdconv!
                let hopeless = try d.requests.add(FilesRequest(
                    areaId: areaId,
                    createdMs: Self.nowMs,
                    action: .writeConversationFile,
                    path: item.path,
                    conversationId: item.id,
                    subpath: "sub/bad-symlink-or-invalid/../../conversation.jsonl",
                    payloadIsDirectory: false,
                )) { payloadURL in
                    try Data("kept-aside-bytes".utf8).write(to: payloadURL)
                }
                _ = hopeless
                await FilesRequestRunner.shared.run()
                #expect(d.requests.all().isEmpty)
                let unsavedDir = FileProviderBridgeContract.stateDirectoryURL(containerURL: d.group)
                    .appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
                let unsavedNames = (try? FileManager.default.contentsOfDirectory(atPath: unsavedDir.path)) ?? []
                #expect(unsavedNames.contains { $0.hasSuffix("-conversation.jsonl") })
                #expect(unsavedNames.allSatisfy { !$0.hasSuffix(".fdconv") })
            }
        }
    }
#endif
