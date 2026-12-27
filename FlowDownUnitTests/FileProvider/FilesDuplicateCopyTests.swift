#if !targetEnvironment(macCatalyst)
    import Combine
    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import OrderedCollections
    import os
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

        // MARK: Sync On, Step By Step

        typealias Device = FilesRequestTests.Device
        typealias Item = FilesRequestTests.Item

        private static let picture = "picture.png"

        /// A conversation in two files, both shown in Files, and FlowDown not running. Each has a message of its own, and the
        /// extra one a picture.
        @MainActor
        private static func withTwoFiles(_ label: String, _ body: @MainActor (Device, _ original: Item, _ extra: Item) async throws -> Void) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let d = try Device(label)
            do {
                try await d.launch()
                let original = try d.add(["a"]), extra = try duplicate(original)
                try append("extra", ms: FilesRequestTests.base + 30000, to: extra)
                let attachment = ConversationPackage.attachmentURL(package: extra.url, fileName: picture)
                try FileManager.default.createDirectory(at: attachment.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("picture".utf8).write(to: attachment)
                await d.quit()
                try await d.launch()
                await d.quit()
                try await body(d, original, extra)
            } catch {
                await d.finish()
                throw error
            }
            await d.finish()
        }

        private static func append(_ entry: String, ms: Int64, to item: Item) throws {
            let jsonl = ConversationPackage.jsonlURL(package: item.url)
            try ConversationFileWriter.appending(ConvArea.user(entry, parent: "a", ms: ms, text: entry), to: Data(contentsOf: jsonl)).write(to: jsonl)
        }

        @MainActor
        private static func expectOnly(
            _ kept: Item, entries: [String] = ["a", "extra", "newest"], not removed: Item, _ d: Device, _ when: Comment, sourceLocation: SourceLocation = #_sourceLocation,
        ) throws {
            #expect(!F.exists(removed.url), when, sourceLocation: sourceLocation)
            try #require(F.exists(kept.url), when, sourceLocation: sourceLocation)
            #expect(try d.contents(kept).lines.compactMap(\.id) == entries, when, sourceLocation: sourceLocation)
            #expect(F.exists(ConversationPackage.attachmentURL(package: kept.url, fileName: picture)), when, sourceLocation: sourceLocation)
            #expect(d.deletedAt(kept) == nil, when, sourceLocation: sourceLocation)
            #expect(d.requests.all().isEmpty, when, sourceLocation: sourceLocation)
            #expect(ConversationManager.shared.conversations.value[kept.id] != nil, when, sourceLocation: sourceLocation)
        }

        /// The request as it is on the disk.
        @MainActor
        private static func stored(_ d: Device) throws -> (url: URL, json: [String: Any]) {
            let request = try #require(d.requests.all().first)
            let url = d.requests.folderURL.appendingPathComponent("\(request.order)-\(request.id)/request.json")
            return try (url, #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]))
        }

        /// The request as the version before would have written it.
        @MainActor
        private static func storeAsVersionOne(_ d: Device) throws {
            let (url, written) = try stored(d)
            let known: Set<String> = ["version", "id", "order", "areaId", "createdMs", "action", "path", "conversationId", "name"]
            var json = written.filter { known.contains($0.key) }
            json["version"] = 1
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            try #require(d.requests.all().count == 1)
        }

        /// The app is stopped once, right after `step`.
        @MainActor
        private static func stopApp(after step: FilesRequestRunner.Step, _ d: Device) async throws {
            let isDead = OSAllocatedUnfairLock(initialState: false)
            FilesRequestRunner.shared.setStepHookForTesting { at, _ in
                try isDead.withLock {
                    if at == step { $0 = true }
                    if $0 { throw CancellationError() }
                }
            }
            try await d.openData()
            await FilesRequestRunner.shared.run()
            #expect(isDead.withLock { $0 })
            // `quit()` takes the hook away first, and a run that was woken meanwhile would go on without it.
            FilesCopyKeeper.shared.closeForTesting()
            await FilesRequestRunner.shared.run()
            await d.quit()
        }

        @Test(arguments: [false, true]) @MainActor
        func `what only the deleted file has goes into the one that stays`(deletesOriginal: Bool) async throws {
            try await Self.withTwoFiles("duplicate-merged") { d, original, extra in
                let (gone, kept) = deletesOriginal ? (original, extra) : (extra, original)
                _ = try d.files().deleteItem(withIdentifier: gone.fileId)
                #expect(F.exists(gone.url))
                try await d.launch()
                try Self.expectOnly(kept, not: gone, d, "carried out")
                let shown = try Self.names(in: d.files(), besides: original)
                #expect(shown.contains(kept.fileId.rawValue) && !shown.contains(gone.fileId.rawValue))
                await d.quit()
                try await d.launch()
                try Self.expectOnly(kept, not: gone, d, "after the next launch")
            }
        }

        @Test(arguments: FilesRequestRunner.Step.allCases) @MainActor
        func `an app stopped after any step removes only the file that was deleted`(step: FilesRequestRunner.Step) async throws {
            try await Self.withTwoFiles("duplicate-stopped") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                try await Self.stopApp(after: step, d)
                try await d.launch()
                try Self.expectOnly(original, not: extra, d, "after \(step)")
            }
        }

        @Test @MainActor
        func `an app stopped between the merge and the delete merges once and deletes one file`() async throws {
            try await Self.withTwoFiles("duplicate-between") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                let isStopped = OSAllocatedUnfairLock(initialState: false)
                let jsonl = ConversationPackage.jsonlURL(package: original.url)
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == extra.url.lastPathComponent, let data = try? Data(contentsOf: jsonl),
                          ConversationFileContents.parse(data).lines.contains(where: { $0.id == "extra" })
                    else { return }
                    // The next thing asked is whether the delete may be made.
                    let isFirst = isStopped.withLock { isStopped in
                        defer { isStopped = true }
                        return !isStopped
                    }
                    if isFirst { FilesRequestRunner.shared.stop() }
                }
                defer { DataAreaFiles.accessProbe = nil }
                try await d.launch()
                #expect(isStopped.withLock { $0 }, "the merge comes before the delete")
                await d.settle()
                try Self.expectOnly(original, not: extra, d, "carried out again")
            }
        }

        @Test(arguments: [false, true]) @MainActor
        func `a request of the version before removes only the file it names`(isStopped: Bool) async throws {
            try await Self.withTwoFiles("duplicate-before") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                try Self.storeAsVersionOne(d)
                if isStopped { try await Self.stopApp(after: .archived, d) }
                try await d.launch()
                try Self.expectOnly(original, not: extra, d, "carried out")
            }
        }

        @Test @MainActor
        func `a request of the version before for a file that is gone leaves the other one alone`() async throws {
            try await Self.withTwoFiles("duplicate-before-gone") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                try Self.storeAsVersionOne(d)
                try FileManager.default.removeItem(at: extra.url)
                try await d.launch()
                try #require(F.exists(original.url))
                #expect(try d.contents(original).lines.compactMap(\.id) == ["a", "newest"])
                #expect(d.deletedAt(original) == nil)
                #expect(ConversationManager.shared.conversations.value[original.id] != nil)
                #expect(d.requests.all().map(\.path) == [extra.path])
            }
        }

        /// What iCloud may do to the file that stays when the merge is done and the delete is not.
        enum Meanwhile: CaseIterable, Sendable { case isRemoved, isReplacedByAnOlderOne }

        @Test(arguments: Meanwhile.allCases) @MainActor
        func `a file is not deleted when the one that stays lost what was merged`(meanwhile: Meanwhile) async throws {
            try await Self.withTwoFiles("duplicate-lost") { d, original, extra in
                // An attachment that is not in the other one keeps the file by itself.
                try FileManager.default.removeItem(at: ConversationPackage.attachmentURL(package: extra.url, fileName: Self.picture).deletingLastPathComponent())
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                let jsonl = ConversationPackage.jsonlURL(package: original.url)
                let older = try Data(contentsOf: jsonl)
                let isOver = OSAllocatedUnfairLock(initialState: false)
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == extra.url.lastPathComponent, let data = try? Data(contentsOf: jsonl),
                          ConversationFileContents.parse(data).lines.contains(where: { $0.id == "extra" })
                    else { return }
                    isOver.withLock { isOver in
                        guard !isOver else { return }
                        isOver = true
                        switch meanwhile {
                        case .isRemoved: try? FileManager.default.removeItem(at: original.url)
                        case .isReplacedByAnOlderOne: try? older.write(to: jsonl)
                        }
                    }
                }
                defer { DataAreaFiles.accessProbe = nil }
                try await d.launch()
                #expect(isOver.withLock { $0 }, "the merge comes before the delete")
                #expect(F.exists(extra.url) && d.deletedAt(original) == nil)

                // As if enough time had passed.
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(d.requests.all().isEmpty && d.deletedAt(original) == nil)
                #expect(ConversationManager.shared.conversations.value[original.id] != nil)
                switch meanwhile {
                case .isRemoved:
                    #expect(try d.contents(extra).lines.compactMap(\.id) == ["a", "extra"])
                case .isReplacedByAnOlderOne:
                    #expect(!F.exists(extra.url))
                    #expect(try d.contents(original).lines.compactMap(\.id) == ["a", "extra", "newest"])
                }
            }
        }

        /// It reads version 1 only, and would delete the whole conversation.
        @Test @MainActor
        func `the version before passes over a request for one file of two`() async throws {
            try await Self.withTwoFiles("duplicate-version") { d, _, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                #expect(try Self.stored(d).json["version"] as? Int != 1)
            }
            try await Self.withTwoFiles("duplicate-version-one") { d, original, extra in
                try FileManager.default.removeItem(at: extra.url)
                try await d.launch()
                let shown = FilesCopy.conversationsURL(root: d.copy).appendingPathComponent(extra.path, isDirectory: true)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { !F.exists(shown) }
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: original.fileId)
                #expect(try Self.stored(d).json["version"] as? Int == 1)
            }
        }

        @Test @MainActor
        func `a file that cannot be merged is not deleted and Files shows it again`() async throws {
            try await Self.withTwoFiles("duplicate-damaged") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                let extraJSONL = ConversationPackage.jsonlURL(package: extra.url)
                try (Data(contentsOf: extraJSONL) + Data("not a record\n".utf8)).write(to: extraJSONL)
                let files = [original, extra].map { ConversationPackage.jsonlURL(package: $0.url) }
                let before = try files.map { try Data(contentsOf: $0) }
                for _ in 0 ..< 2 {
                    try await d.launch()
                    #expect(try files.map { try Data(contentsOf: $0) } == before)
                    #expect(d.requests.all().isEmpty && d.deletedAt(original) == nil)
                    #expect(ConversationManager.shared.conversations.value[original.id] != nil)
                    #expect(try Self.names(in: d.files(), besides: original).contains(extra.fileId.rawValue))
                    await d.quit()
                }
            }
        }

        @Test @MainActor
        func `both files stay while the merge cannot be written and a delete of the other waits for it`() async throws {
            try await Self.withTwoFiles("duplicate-unwritable") { d, original, extra in
                for item in [extra, original] { _ = try d.files().deleteItem(withIdentifier: item.fileId) }
                func set(_ permissions: Int) throws {
                    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: original.url.path)
                }
                try set(0o555)
                defer { try? set(0o755) }
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [extra.path, original.path])
                #expect(try d.contents(original).lines.compactMap(\.id) == ["a", "newest"] && d.contents(extra).lines.compactMap(\.id) == ["a", "extra"])
                #expect(d.deletedAt(original) == nil)

                try set(0o755)
                // As if enough time had passed.
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(!F.exists(original.url) && !F.exists(extra.url) && d.deletedAt(original) != nil)
            }
        }

        @Test(arguments: [false, true]) @MainActor
        func `deleting both files deletes the conversation`(originalFirst: Bool) async throws {
            try await Self.withTwoFiles("duplicate-both") { d, original, extra in
                // Written on a device whose clock is ahead.
                try Self.append("ahead", ms: ConversationTimestamp.milliseconds(of: Date()) + 3_600_000, to: originalFirst ? original : extra)
                try await d.launch()
                await d.quit()
                for item in originalFirst ? [original, extra] : [extra, original] { _ = try d.files().deleteItem(withIdentifier: item.fileId) }
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(!F.exists(original.url) && !F.exists(extra.url) && d.deletedAt(original) != nil)
                #expect(ConversationManager.shared.conversations.value[original.id] == nil)
            }
        }

        @Test @MainActor
        func `a file that has become the only one stays`() async throws {
            try await Self.withTwoFiles("duplicate-last") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                // On another device.
                try FileManager.default.removeItem(at: original.url)
                for _ in 0 ..< 2 {
                    try await d.launch()
                    try Self.expectOnly(extra, entries: ["a", "extra"], not: original, d, "with one file left")
                    await d.quit()
                }
            }
        }

        @Test @MainActor
        func `an extra file that comes back is merged again or left alone`() async throws {
            try await Self.withTwoFiles("duplicate-again") { d, original, extra in
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.copyItem(at: extra.url, to: aside)
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                try await Self.stopApp(after: .archived, d)
                // Before the request is done, with one message more.
                try FileManager.default.copyItem(at: aside, to: extra.url)
                try Self.append("later", ms: FilesRequestTests.base + 90000, to: extra)
                try await d.launch()
                try Self.expectOnly(original, entries: ["a", "extra", "newest", "later"], not: extra, d, "came back before it was done")
                await d.quit()
                // After it: nobody deleted this one.
                try FileManager.default.copyItem(at: aside, to: extra.url)
                for _ in 0 ..< 2 {
                    try await d.launch()
                    #expect(F.exists(original.url) && F.exists(extra.url) && d.deletedAt(original) == nil)
                    #expect(ConversationManager.shared.conversations.value[original.id] != nil)
                    await d.quit()
                }
            }
        }

        @Test @MainActor
        func `the delete waits until the file that stays is downloaded`() async throws {
            try await Self.withTwoFiles("duplicate-away") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                let aside = d.sandbox.folder.appendingPathComponent("aside.fdconv")
                try FileManager.default.moveItem(at: original.url, to: aside)
                let placeholder = try F.placeholder(for: original.url)
                try await d.launch()
                #expect(F.exists(extra.url) && d.requests.all().count == 1 && d.deletedAt(original) == nil)
                await d.quit()
                try FileManager.default.removeItem(at: placeholder)
                try FileManager.default.moveItem(at: aside, to: original.url)
                try await d.launch()
                try Self.expectOnly(original, not: extra, d, "downloaded")
            }
        }

        @Test @MainActor
        func `a delete that waited for a download for too long ends and later changes go on`() async throws {
            try await Self.withTwoFiles("duplicate-never") { d, original, extra in
                let attachment = ConversationPackage.attachmentURL(package: extra.url, fileName: Self.picture)
                try FileManager.default.removeItem(at: attachment)
                _ = try F.placeholder(for: attachment)
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                _ = try d.files().renameItem(withIdentifier: original.fileId, toName: "Later.fdconv")
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [extra.path, original.path])

                var old = try #require(d.requests.all().first)
                old.createdMs -= 8 * 86_400_000
                try d.requests.update(old)
                await d.quit()
                // FlowDown did not run all the time: the download is only asked for now.
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [extra.path, original.path])

                FilesRequestRunner.shared.setTriedForTesting(old.id)
                await d.settle()
                #expect(d.requests.all().isEmpty)
                #expect(F.exists(extra.url) && d.deletedAt(original) == nil)
                #expect(try ConversationInfo(contents: d.contents(original)).title == "Later")
                #expect(try Self.names(in: d.files(), besides: original).contains(extra.fileId.rawValue))
            }
        }

        @Test @MainActor
        func `a delete that failed for too long ends and later changes go on`() async throws {
            try await Self.withTwoFiles("duplicate-failing") { d, original, extra in
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                _ = try d.files().renameItem(withIdentifier: original.fileId, toName: "Later.fdconv")
                // The merge puts a new file into this folder. A rename only adds to the one that is there.
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: original.url.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: original.url.path) }
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [extra.path, original.path])
                await d.quit()

                var old = try #require(d.requests.all().first)
                old.createdMs -= 8 * 86_400_000
                try d.requests.update(old)
                try await d.launch()
                #expect(d.requests.all().map(\.path) == [extra.path, original.path])
                await d.quit()

                FilesRequestRunner.shared.setTriedForTesting(old.id)
                try await d.launch()
                #expect(d.requests.all().isEmpty)
                #expect(F.exists(extra.url) && d.deletedAt(original) == nil)
                #expect(try ConversationInfo(contents: d.contents(original)).title == "Later")
                #expect(try Self.names(in: d.files(), besides: original).contains(extra.fileId.rawValue))
            }
        }

        /// Given in FlowDown while the file was not downloaded and its conversation not known. `isGone`: another device
        /// removed the file before the delete is carried out.
        @Test(arguments: [false, true]) @MainActor
        func `a name given to the deleted file goes to the one that stays`(isGone: Bool) async throws {
            try await Self.withTwoFiles("duplicate-named") { d, original, extra in
                try await d.launch()
                let file = PendingConversationEdits.fileURL(root: d.area.conversationsURL)
                try PendingConversationEdits.record(
                    PendingConversationEdit(conversationId: nil, packagePath: extra.path, creationMs: FilesRequestTests.base, info: ConversationInfo(title: "Given Here")),
                    in: file,
                )
                await d.quit()
                _ = try d.files().deleteItem(withIdentifier: extra.fileId)
                if isGone { try FileManager.default.removeItem(at: extra.url) }
                // After the first look at the disk, the list only knows what it is told.
                let savedScanner = ConversationManager.makePackageScanner
                defer { ConversationManager.makePackageScanner = savedScanner }
                ConversationManager.makePackageScanner = { NotingScanner($0, looks: DataAreaNotes<String>()) }
                try await d.launch()
                #expect(!F.exists(extra.url) && d.requests.all().isEmpty && d.deletedAt(original) == nil)
                #expect(try ConversationInfo(contents: d.contents(original)).title == "Given Here")
                #expect(PendingConversationEdits.all(in: file).isEmpty)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { ConversationManager.shared.conversations.value[original.id]?.title == "Given Here" }
            }
        }

        @Test @MainActor
        func `an open conversation goes on in the file that stays`() async throws {
            try await Self.withTwoFiles("duplicate-open") { d, original, extra in
                try await d.launch()
                let session = ConversationSessionManager.shared.session(for: original.id)
                await session.waitUntilOpen()
                // The one the app has open: it has the newest message.
                _ = try d.files().deleteItem(withIdentifier: original.fileId)
                await d.settle()
                try Self.expectOnly(extra, not: original, d, "carried out")
                ConversationManager.shared.editConversation(identifier: original.id) { $0.update(\.title, to: "Goes On") }
                await d.settle()
                #expect(!F.exists(original.url))
                #expect(try ConversationInfo(contents: d.contents(extra)).title == "Goes On")
                #expect(ConversationManager.shared.conversations.value[original.id]?.title == "Goes On")
            }
        }

        // MARK: A Notification From Files

        /// Lists what is there when asked, notes that it was asked, and tells of nothing by itself.
        private final class NotingScanner: DataAreaPackageScanner, @unchecked Sendable {
            private let area: any DataArea
            private let looks: DataAreaNotes<String>
            init(_ area: any DataArea, looks: DataAreaNotes<String>) { (self.area, self.looks) = (area, looks) }

            private var disk: DataAreaDiscovery {
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
            }

            func scan() -> DataAreaDiscovery {
                looks.add("scan")
                return disk
            }

            func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) { onUpdate(disk) }
            func triggerScan() { looks.add("triggerScan") }
            func checkForChanges() { looks.add("checkForChanges") }
            func stop() {}
        }

        @Test @MainActor
        func `with sync on, a notification from Files starts only what was changed there`() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let looks = DataAreaNotes<String>()
            let savedScanner = ConversationManager.makePackageScanner
            defer { ConversationManager.makePackageScanner = savedScanner }
            let d = try Device("notified")
            do {
                try await d.launch()
                let item = try d.add(["a"])
                await d.quit()
                ConversationManager.makePackageScanner = { NotingScanner($0, looks: looks) }
                try await d.launch()
                let manager = ConversationManager.shared
                try #require(manager.conversations.value[item.id] != nil)
                let before = looks.all.count
                // Nothing tells the app of this one, so only a look at the whole disk finds it.
                let untold = try d.add(["b"])
                _ = try d.files().renameItem(withIdentifier: item.fileId, toName: "From Files.fdconv")
                for _ in 0 ..< 20 { manager.handleFileProviderExternalChange() }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { d.requests.all().isEmpty && manager.conversations.value[item.id]?.title == "From Files" }
                await manager.files.activeReconciler?.waitUntilIdle()
                #expect(looks.all.dropFirst(before).isEmpty)
                #expect(manager.conversations.value[untold.id] == nil)
            } catch {
                await d.finish()
                throw error
            }
            await d.finish()
        }

        // MARK: Sync Off

        @Test
        func `with sync off, deleting the extra copy of a conversation in Files keeps the conversation`() throws {
            let after = try Self.withSyncOff(.deletesExtraInFiles)
            let whole = Kept(entries: ["a", "newest"], isMarkedDeleted: false)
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
            let (group, root, files) = try localFiles()
            defer { try? FileManager.default.removeItem(at: group) }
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

        /// Files with the data on this device only: its container, the folder of conversations and the extension's store.
        private static func localFiles() throws -> (group: URL, root: URL, files: MappedFileProviderStore) {
            let group = FileManager.default.temporaryDirectory.appendingPathComponent("duplicate-\(UUID().uuidString)", isDirectory: true)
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
            return (group, root, files)
        }

        @Test(arguments: [false, true])
        func `with sync off, what only the deleted file has goes into the one that stays`(deletesOriginal: Bool) throws {
            let (group, root, files) = try Self.localFiles()
            defer { try? FileManager.default.removeItem(at: group) }
            defer { files.unregisterLocalStateRegistrations() }
            let (original, extra) = try Self.twoFiles(root)
            let (gone, kept) = deletesOriginal ? (original, extra) : (extra, original)
            _ = try files.deleteItem(withIdentifier: gone.fileId)
            for _ in 0 ..< 2 {
                #expect(!F.exists(gone.url))
                #expect(try ConvArea.contents(kept.url).lines.compactMap(\.id) == ["a", "extra", "newest"])
                #expect(!F.exists(ConversationDeletion.markerURL(root: root, conversationId: original.id)))
                ConversationDeletion.cleanUp(root: root)
            }
            _ = try files.deleteItem(withIdentifier: kept.fileId)
            #expect(!F.exists(kept.url) && F.exists(ConversationDeletion.markerURL(root: root, conversationId: original.id)))
        }

        @Test
        func `with sync off, a file that cannot be merged is not deleted`() throws {
            let (group, root, files) = try Self.localFiles()
            defer { try? FileManager.default.removeItem(at: group) }
            defer { files.unregisterLocalStateRegistrations() }
            let (original, extra) = try Self.twoFiles(root)
            let extraJSONL = ConversationPackage.jsonlURL(package: extra.url)
            try (Data(contentsOf: extraJSONL) + Data("not a record\n".utf8)).write(to: extraJSONL)
            let jsonls = [original, extra].map { ConversationPackage.jsonlURL(package: $0.url) }
            let before = try jsonls.map { try Data(contentsOf: $0) }
            for item in [extra, original] {
                #expect(throws: (any Error).self) { try files.deleteItem(withIdentifier: item.fileId) }
                #expect(try jsonls.map { try Data(contentsOf: $0) } == before)
                #expect(!F.exists(ConversationDeletion.markerURL(root: root, conversationId: original.id)))
            }
        }

        @Test
        func `removing an extra copy merges its files directory and refuses removal while a user file is undownloaded`() throws {
            try DataAreaSandbox.with("duplicate-extra-files") { sandbox in
                let root = try ConvArea.area(sandbox).conversationsURL
                let (original, extra) = try Self.twoFiles(root)
                let origFiles = ConversationPackage.filesURL(package: original.url)
                let extraFiles = ConversationPackage.filesURL(package: extra.url)
                try FileManager.default.createDirectory(at: origFiles, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: extraFiles.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
                try Data("orig-shared".utf8).write(to: origFiles.appendingPathComponent("shared.txt"))
                try Data("extra-shared".utf8).write(to: extraFiles.appendingPathComponent("shared.txt"))
                try Data("only-in-extra".utf8).write(to: extraFiles.appendingPathComponent("sub/extra.csv"))
                let placeholder = try F.placeholder(for: extraFiles.appendingPathComponent("waiting.bin"))

                let others = try FilesExtraCopy.others(of: original.id, besides: extra.path, root: root)
                // Refuses to remove extra copy while waiting.bin in extra/files/ is undownloaded.
                let firstOutcome = try FilesExtraCopy.remove(extra.url, others: others)
                if case .notDownloaded = firstOutcome {
                    // expected
                } else {
                    Issue.record("expected .notDownloaded, got \(firstOutcome)")
                }
                #expect(F.exists(extra.url))

                // Once downloaded, merges files/ (preserving differing shared.txt as conflict copy) and removes extra.
                try FileManager.default.removeItem(at: placeholder)
                try Data("arrived-bin".utf8).write(to: extraFiles.appendingPathComponent("waiting.bin"))
                let outcome = try FilesExtraCopy.remove(extra.url, others: others)
                #expect(outcome == .merged(into: original.url))
                #expect(!F.exists(extra.url))
                #expect(try Data(contentsOf: origFiles.appendingPathComponent("shared.txt")) == Data("orig-shared".utf8))
                #expect(try Data(contentsOf: origFiles.appendingPathComponent("shared (conflict).txt")) == Data("extra-shared".utf8))
                #expect(try Data(contentsOf: origFiles.appendingPathComponent("sub/extra.csv")) == Data("only-in-extra".utf8))
                #expect(try Data(contentsOf: origFiles.appendingPathComponent("waiting.bin")) == Data("arrived-bin".utf8))
            }
        }

        private static func twoFiles(_ root: URL) throws -> (original: Item, extra: Item) {
            let id = F.newId()
            let url = try F.package(id: id, entries: ["a"], root: root, creationMs: FilesRequestTests.base)
            let original = try Item(id: id, path: #require(FDConvStore.relativePath(ofPackage: url, root: root)), url: url)
            let extra = try duplicate(original)
            try append("extra", ms: FilesRequestTests.base + 30000, to: extra)
            return (original, extra)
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
