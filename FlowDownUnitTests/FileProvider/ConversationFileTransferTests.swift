#if !targetEnvironment(macCatalyst)
    @preconcurrency @testable import FlowDown
    import Foundation
    @testable import Storage
    import Testing
    import ZIPFoundation

    /// Export Conversation File, and opening a `.fdconv`, as the app does them.
    @Suite(.serialized, .globalAppState)
    struct ConversationFileTransferTests {
        typealias Device = FilesRequestTests.Device

        @MainActor
        private static func with(_ label: String, _ body: @MainActor (Device) async throws -> Void) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let device = try Device(label)
            do {
                try await device.launch()
                try await body(device)
            } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }

        /// A conversation the app lists, with a title and a message.
        @MainActor
        private static func add(_ title: String, to d: Device) async throws -> FilesRequestTests.Item {
            let item = try d.add([])
            let entries = try [ConvArea.user("a", parent: nil, ms: FilesRequestTests.base + 1, text: "hello")] + ConversationInfo(title: title).records(parentId: "a").map { record in
                ConversationEntry(id: record.id, parentId: record.parentId, timestamp: ConversationTimestamp.string(milliseconds: FilesRequestTests.base + 2), body: record.body)
            }
            for entry in entries { try DataAreaFiles.append(entry, to: ConversationPackage.jsonlURL(package: item.url)) }
            await withCheckedContinuation { listed in
                ConversationManager.shared.conversationFileWritten(item.id, packageURL: item.url) { listed.resume() }
            }
            try #require(ConversationManager.shared.conversation(identifier: item.id)?.title == title)
            return item
        }

        @Test @MainActor
        func `an exported conversation can be opened again, also after it was deleted`() async throws {
            try await Self.with("transfer-round-trip") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Plans: May/June", to: d)
                let jsonl = try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url))
                let zip = try await manager.exportConversationFile(identifier: item.id)
                defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
                #expect(zip.lastPathComponent == "Plans_ May_June.zip")
                #expect(try FileManager.default.contentsOfDirectory(atPath: zip.deletingLastPathComponent().path) == ["Plans_ May_June.zip"])

                let folder = d.sandbox.folder.appendingPathComponent("unzipped", isDirectory: true)
                try FileManager.default.unzipItem(at: zip, to: folder)
                let file = folder.appendingPathComponent("Plans_ May_June.fdconv", isDirectory: true)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: file)) == jsonl)

                #expect(try await manager.importConversationFile(at: file) == item.id)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)) == jsonl)

                manager.deleteConversation(identifier: item.id)
                try DataAreaQueue.conversation(item.id).run {}
                try #require(d.package(ofId: item.id) == nil)
                let back = try await manager.importConversationFile(at: file)
                #expect(back != item.id)
                #expect(manager.conversation(identifier: back)?.title == "Plans: May/June")
                #expect(manager.conversation(identifier: item.id) == nil)
                #expect(DataAreaFixtures.exists(file), "the file itself stays")
            }
        }

        @Test @MainActor
        func `a conversation the list knew only from iCloud is exported once its file is here`() async throws {
            try await Self.with("transfer-stand-in") { d in
                let manager = ConversationManager.shared
                await d.quit()
                let item = try d.add(["a"])
                let kept = d.sandbox.folder.appendingPathComponent("kept.fdconv", isDirectory: true)
                try FileManager.default.moveItem(at: item.url, to: kept)
                let placeholder = try DataAreaFixtures.placeholder(for: item.url)
                try await d.launch()
                let standIn = ConversationIndex.placeholderId(forPackagePath: item.path)
                try #require(manager.conversation(identifier: standIn) != nil && manager.conversation(identifier: item.id) == nil)

                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: kept, to: item.url)
                let zip = try await manager.exportConversationFile(identifier: standIn)
                defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
                let folder = d.sandbox.folder.appendingPathComponent("unzipped", isDirectory: true)
                try FileManager.default.unzipItem(at: zip, to: folder)
                let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
                let (exported, own) = try (Data(contentsOf: ConversationPackage.jsonlURL(package: file)), Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)))
                #expect(exported == own)
                #expect(manager.conversation(identifier: item.id) != nil && manager.conversation(identifier: standIn) == nil)
            }
        }

        @Test @MainActor
        func `nothing is exported while a reply is received or something is not written yet`() async throws {
            try await Self.with("transfer-incomplete") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Busy", to: d)
                ConversationSessionManager.shared.markSessionExecuting(item.id)
                await #expect(throws: NSError.self) { try await manager.exportConversationFile(identifier: item.id) }
                ConversationSessionManager.shared.markSessionCompleted(item.id)

                let hook = FDConvStore.beforeAsyncFileWrite
                FDConvStore.beforeAsyncFileWrite = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
                defer { FDConvStore.beforeAsyncFileWrite = hook }
                let store = try #require(ConversationSessionManager.shared.session(for: item.id).engine?.store)
                _ = try store.appendWithoutWaiting([FDConvStore.Record(id: "late", parentId: "a", body: ConvArea.user("late", parent: "a", ms: 0, text: "late").body)])
                try await ConvTest.waitUntil { store.unwrittenError != nil }
                await #expect(throws: NSError.self) { try await manager.exportConversationFile(identifier: item.id) }

                FDConvStore.beforeAsyncFileWrite = hook
                _ = try store.appendWithoutWaiting([FDConvStore.Record(id: "later", parentId: "late", body: ConvArea.user("later", parent: "late", ms: 0, text: "later").body)])
                try await ConvTest.waitUntil { store.unwrittenError == nil }
                let zip = try await manager.exportConversationFile(identifier: item.id)
                try FileManager.default.removeItem(at: zip.deletingLastPathComponent())
            }
        }

        @Test @MainActor
        func `a file that is no conversation is refused in words, and nothing of it stays`() async throws {
            try await Self.with("transfer-damaged") { d in
                let file = d.sandbox.folder.appendingPathComponent("broken.fdconv", isDirectory: true)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                try Data("nothing".utf8).write(to: ConversationPackage.jsonlURL(package: file))
                let before = DataAreaSandbox.snapshot(of: d.area.rootURL)
                do {
                    _ = try await ConversationManager.shared.importConversationFile(at: file)
                    Issue.record("it was opened")
                } catch { #expect(error.localizedDescription == String(localized: "This file is damaged, or it is not a FlowDown conversation.")) }
                #expect(DataAreaSandbox.snapshot(of: d.area.rootURL) == before)
            }
        }

        @Test @MainActor
        func `nothing is exported from a data area the app has left meanwhile`() async throws {
            try await Self.with("transfer-switched") { d in
                let item = try await Self.add("Here", to: d)
                do {
                    _ = try await ConversationManager.shared.exportConversationFile(identifier: item.id) { _ in FDConvDataArea.resetForTesting() }
                    Issue.record("it was exported")
                } catch { #expect((error as NSError).code == 404, "\(error)") }
            }
        }

        /// A file as iOS puts it down when it is shared, and the folder.
        @MainActor
        private static func share(_ item: FilesRequestTests.Item, _ d: Device) throws -> URL {
            let inbox = d.sandbox.folder.appendingPathComponent("Inbox", isDirectory: true)
            ConversationManager.inboxURL = inbox
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let file = inbox.appendingPathComponent("Shared.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: item.url, to: file)
            return file
        }

        @Test @MainActor
        func `a shared file stays until it is taken in, which the next launch tries again`() async throws {
            let saved = (ConversationManager.inboxURL, ConversationManager.conversationDownloadLimit)
            defer { (ConversationManager.inboxURL, ConversationManager.conversationDownloadLimit) = saved }
            ConversationManager.conversationDownloadLimit = 0.1
            try await Self.with("transfer-inbox") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Shared", to: d)
                let file = try Self.share(item, d)
                try FileManager.default.removeItem(at: item.url)
                let marker = ConversationDeletion.markerURL(root: d.area.conversationsURL, conversationId: item.id)
                try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                let placeholder = try DataAreaFixtures.placeholder(for: marker)
                await #expect(throws: Error.self) { try await manager.importConversationFile(at: file) }
                #expect(DataAreaFixtures.exists(file), "nobody may have another")

                try FileManager.default.removeItem(at: placeholder)
                await manager.importConversationFilesLeftInInbox()
                #expect(manager.conversation(identifier: item.id)?.title == "Shared")
                #expect(!DataAreaFixtures.exists(file))

                // One this launch opens is not taken twice.
                let again = try Self.share(item, d)
                let opened = Task { @MainActor in try await manager.openConversationFile(at: again) }
                let left = Task { @MainActor in await manager.importConversationFilesLeftInInbox() }
                await left.value
                #expect(try await opened.value == item.id)
                #expect(!DataAreaFixtures.exists(again))

                // It can never be taken in, and nobody is told as when it is opened.
                let inFiles = d.sandbox.folder.appendingPathComponent("Files", isDirectory: true)
                try FileManager.default.createDirectory(at: inFiles, withIntermediateDirectories: true)
                let breaks: [(URL) throws -> Void] = [
                    { try Data("nothing".utf8).write(to: $0) },
                    {
                        try FileManager.default.removeItem(at: $0)
                        try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
                    },
                ]
                for damage in breaks {
                    let broken = try Self.share(item, d)
                    try damage(ConversationPackage.jsonlURL(package: broken))
                    let kept = await manager.importConversationFilesLeftInInbox(visibleFolder: inFiles)
                    #expect(kept.count == 1 && !DataAreaFixtures.exists(broken))
                    #expect(try DataAreaFixtures.exists(inFiles.appendingPathComponent(#require(kept.first).fileName)), "it is the person's")
                    #expect(await manager.importConversationFilesLeftInInbox(visibleFolder: inFiles).isEmpty, "said once")
                }
            }
        }

        @Test @MainActor
        func `a shared file with a folder among its attachments is taken in without that`() async throws {
            let saved = ConversationManager.inboxURL
            defer { ConversationManager.inboxURL = saved }
            try await Self.with("transfer-folder") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Shared", to: d)
                let file = try Self.share(item, d)
                manager.deleteConversation(identifier: item.id)
                try DataAreaQueue.conversation(item.id).run {}
                let named = "\(String(repeating: "a", count: 64)).png", ms = FilesRequestTests.base + 3
                let holds = PIContentBlock.text(PITextContent(text: "", fd: BlockFD(kind: "document", file: named, name: "a.md")))
                try ConversationFileWriter.append(ConversationEntry(
                    id: "b", parentId: "a", timestamp: ConversationTimestamp.string(milliseconds: ms),
                    body: .message(.user(PIUserMessage(content: .blocks([holds]), timestamp: ms))),
                ), toFileAt: ConversationPackage.jsonlURL(package: file))
                for name in [named, "folder"] {
                    let folder = ConversationPackage.attachmentURL(package: file, fileName: name)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                let back = try await manager.importConversationFile(at: file)
                #expect(manager.conversation(identifier: back)?.title == "Shared" && !DataAreaFixtures.exists(file))
                let package = try #require(FDConvStore.packages(root: d.area.conversationsURL).first)
                #expect(ConversationConflictTests.attachments(package).isEmpty)
            }
        }

        @Test @MainActor
        func `a shared file whose reading did not end is not read again by itself, and can be opened from Files`() async throws {
            let saved = ConversationManager.inboxURL
            defer { ConversationManager.inboxURL = saved }
            try await Self.with("transfer-stopped") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Huge", to: d)
                let file = try Self.share(item, d), left = d.sandbox.folder.appendingPathComponent("left.fdconv", isDirectory: true)
                let inFiles = d.sandbox.folder.appendingPathComponent("Files", isDirectory: true)
                try FileManager.default.createDirectory(at: inFiles, withIntermediateDirectories: true)
                await d.settle()
                let package = item.url.standardizedFileURL.path
                let hold = EraseInBackgroundTests.Hold { $0.standardizedFileURL.path == package && DataAreaSwitchCoordinator.shared.isTransitioning }
                defer { hold.end() }
                let opening = Task { try await manager.importConversationFile(at: file) }
                try await hold.reached()
                // What there is when the app ends now.
                try FileManager.default.copyItem(at: file, to: left)
                hold.end()
                #expect(try await opening.value == item.id)
                try #require(!DataAreaFixtures.exists(file))
                manager.deleteConversation(identifier: item.id)
                try DataAreaQueue.conversation(item.id).run {}
                try FileManager.default.moveItem(at: left, to: file)

                #expect(await manager.importConversationFilesLeftInInbox(visibleFolder: inFiles).map(\.fileName) == [file.lastPathComponent])
                #expect(await manager.importConversationFilesLeftInInbox(visibleFolder: inFiles).isEmpty, "said once")
                let kept = inFiles.appendingPathComponent(file.lastPathComponent, isDirectory: true)
                #expect(d.area.map { FDConvStore.packages(root: $0.conversationsURL).isEmpty } == true)
                #expect(DataAreaFixtures.exists(kept) && !DataAreaFixtures.exists(file))

                let back = try await manager.importConversationFile(at: kept, visibleFolder: inFiles)
                #expect(manager.conversation(identifier: back)?.title == "Huge")
                #expect(DataAreaFixtures.exists(kept), "it is the person's now")
            }
        }

        @Test @MainActor
        func `a shared file too large for the memory there is is not read, and can be opened from Files later`() async throws {
            let saved = (ConversationManager.inboxURL, ConversationManager.availableMemory)
            defer { (ConversationManager.inboxURL, ConversationManager.availableMemory) = saved }
            try await Self.with("transfer-too-large") { d in
                let manager = ConversationManager.shared
                let item = try await Self.add("Huge", to: d)
                let file = try Self.share(item, d)
                let inFiles = d.sandbox.folder.appendingPathComponent("Files", isDirectory: true)
                try FileManager.default.createDirectory(at: inFiles, withIntermediateDirectories: true)
                manager.deleteConversation(identifier: item.id)
                try DataAreaQueue.conversation(item.id).run {}
                let size = try Data(contentsOf: ConversationPackage.jsonlURL(package: file)).count

                ConversationManager.availableMemory = { size * 44 }
                let kept = inFiles.appendingPathComponent(file.lastPathComponent, isDirectory: true)
                let moved = await #expect(throws: ConversationFileKeptError.self) { try await manager.importConversationFile(at: file, visibleFolder: inFiles) }
                #expect(moved?.fileName == file.lastPathComponent)
                // Opened there it is the person's own and stays where it is.
                let error = await #expect(throws: CocoaError.self) { try await manager.importConversationFile(at: kept, visibleFolder: inFiles) }
                #expect(error?.code == .fileReadTooLarge && error?.localizedDescription.contains(file.lastPathComponent) == true)
                #expect(DataAreaFixtures.exists(kept) && !DataAreaFixtures.exists(file))
                #expect(d.area.map { FDConvStore.packages(root: $0.conversationsURL).isEmpty } == true)

                ConversationManager.availableMemory = { size * 1000 }
                let back = try await manager.importConversationFile(at: kept, visibleFolder: inFiles)
                #expect(manager.conversation(identifier: back)?.title == "Huge")
            }
        }

        /// What the person reads after `opening`. It is not shown.
        @MainActor
        private static func told(in scene: SceneDelegate, by opening: Task<Void, Never>) async -> [String] {
            await opening.value
            defer {
                NSObject.cancelPreviousPerformRequests(withTarget: scene.mainController)
                scene.mainController.bootAlertMessageQueue = []
            }
            return scene.mainController.bootAlertMessageQueue
        }

        @Test @MainActor
        func `the person reads once that a shared file was too large, and where it is only when it is there`() async throws {
            let saved = (ConversationManager.inboxURL, ConversationManager.availableMemory)
            defer { (ConversationManager.inboxURL, ConversationManager.availableMemory) = saved }
            try await Self.with("transfer-told") { d in
                let scene = SceneDelegate()
                let item = try await Self.add("Huge", to: d)
                let inFiles = d.sandbox.folder.appendingPathComponent("Files", isDirectory: true)
                try FileManager.default.createDirectory(at: inFiles, withIntermediateDirectories: true)
                let noFolder = d.sandbox.folder.appendingPathComponent("no-folder")
                try Data().write(to: noFolder)
                ConversationManager.availableMemory = { 1 }

                let file = try Self.share(item, d)
                for folder in [nil, noFolder] {
                    let texts = await Self.told(in: scene, by: scene.importConversation(from: file, visibleFolder: folder))
                    #expect(texts.count == 1 && texts.first?.contains(CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: file.path]).localizedDescription) == true)
                    #expect(await Self.told(in: scene, by: scene.importConversationsLeftInInbox(visibleFolder: folder)).isEmpty)
                    #expect(DataAreaFixtures.exists(file))
                }

                #expect(await Self.told(in: scene, by: scene.importConversationsLeftInInbox(visibleFolder: inFiles)) == [Self.keptText("Shared.fdconv")])
                #expect(await Self.told(in: scene, by: scene.importConversationsLeftInInbox(visibleFolder: inFiles)).isEmpty)
                let again = try Self.share(item, d)
                let texts = await Self.told(in: scene, by: scene.importConversation(from: again, visibleFolder: inFiles))
                let second = try #require(FileManager.default.contentsOfDirectory(atPath: inFiles.path).first { $0 != "Shared.fdconv" })
                #expect(texts == [Self.keptText(second)] && !DataAreaFixtures.exists(again))
            }
        }

        private static func keptText(_ name: String) -> String {
            String(localized: "“\(name)” could not be opened. It may be too large. It is now in the FlowDown folder in the Files app, where you can open it again or delete it.")
        }

        @Test
        func `a title becomes a file name every system takes`() {
            #expect(ConversationManager.conversationFileName(title: "  ..a/b:c?.\n") == "a_b_c_")
            #expect(ConversationManager.conversationFileName(title: " . ") == String(localized: "Conversation"))
            let long = ConversationManager.conversationFileName(title: String(repeating: "對", count: 200))
            #expect(long.utf8.count == 120 && long.allSatisfy { $0 == "對" })
        }
    }
#endif
