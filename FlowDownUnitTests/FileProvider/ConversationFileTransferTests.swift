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
                let opened = Task { @MainActor in try await manager.importConversationFile(at: again) }
                let left = Task { @MainActor in await manager.importConversationFilesLeftInInbox() }
                await left.value
                #expect(try await opened.value == item.id)
                #expect(!DataAreaFixtures.exists(again))

                let broken = try Self.share(item, d)
                try Data("nothing".utf8).write(to: ConversationPackage.jsonlURL(package: broken))
                await manager.importConversationFilesLeftInInbox()
                #expect(!DataAreaFixtures.exists(broken), "it can never be taken in")
            }
        }

        @Test
        func `a launch clears what earlier ones left, not what is put there while it does`() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clears-\(UUID().uuidString)/Resources", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
            func put(_ name: String, in folder: URL) throws -> URL {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: folder.appendingPathComponent(name))
                return folder.appendingPathComponent(name)
            }
            let old = try put("old", in: folder)
            let interrupted = try put("older", in: folder.deletingLastPathComponent().appendingPathComponent("Resources-1", isDirectory: true))
            let cleared = clearDisposableResources(in: folder)
            #expect(!DataAreaFixtures.exists(old), "out of the way before anything new comes")
            let new = try put("new", in: folder)
            await cleared.value
            #expect(DataAreaFixtures.exists(new) && !DataAreaFixtures.exists(interrupted))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path) == ["Resources"])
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
