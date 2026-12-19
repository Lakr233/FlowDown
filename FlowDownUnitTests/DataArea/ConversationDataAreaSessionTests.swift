@preconcurrency @testable import FlowDown
import Combine
import Foundation
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 3, in the app: conversations of a data area with the switch on (`KWWKPathSwitch`). A new conversation
/// gets no row, and its title and icon are records of its file; an edit appends records without the main thread waiting
/// for the file; a delete lists the conversation and writes its marker; the open conversation's package is watched, so
/// what another device writes is shown, and the conversation's own writes are not read back as changes; a package not
/// downloaded shows the activity row until it is here, and is never removed; the launch lists the files for the list.
/// With the switch off, none of it is in use. Every test ends with its data area scanned (`DataAreaSandbox.finish`).
@Suite(.serialized, .globalAppState)
struct ConversationDataAreaSessionTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures

    struct Area {
        let sandbox: DataAreaSandbox
        let area: any DataArea
        let versions: FakeVersionProvider
        let downloads: DataAreaNotes<String>
        var root: URL { area.conversationsURL }
    }

    /// A data area of a sandbox as the app's folder of conversations, the switch on; everything put back after.
    @MainActor
    static func withArea(_ label: String, iCloud: Bool = false, _ body: @MainActor (Area) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let versions = FakeVersionProvider()
        let downloads = DataAreaNotes<String>()
        let area: any DataArea
        if iCloud {
            area = try ConvArea.iCloudArea(sandbox, versions: versions, downloads: downloads)
        } else {
            area = try ConvArea.area(sandbox, versions: versions)
        }
        let root = area.conversationsURL
        let originalRoot = FDConvSession.packageRoot
        let originalSwitch = ConversationSessionManager.usesConversationFile
        FDConvSession.packageRoot = { root }
        ConversationSessionManager.usesConversationFile = { true }
        defer {
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRoot = originalRoot
            ConversationManager.shared.files.reset()
            ConversationManager.shared.scanAll()
        }
        try await body(Area(sandbox: sandbox, area: area, versions: versions, downloads: downloads))
    }

    /// The conversation as the conversation list shows it.
    @MainActor
    static func listed(_ id: Conversation.ID) -> Conversation? {
        ConversationManager.shared.conversations.value.lazy.map(\.value).first { $0.id == id }
    }

    /// The session closed and dropped (its watcher stopped).
    @MainActor
    static func close(_ id: Conversation.ID) {
        ConversationSessionManager.shared.cachedSession(for: id)?.engine?.close()
        ConversationSessionManager.shared.invalidateSession(for: id)
    }

    /// Lets the watcher see the writes so far: its looks on the conversation's queue, then their hop to the main thread.
    @MainActor
    static func settle(_ id: String) async throws {
        try await Task.sleep(for: .milliseconds(400))
        try await DataAreaQueue.conversation(id).perform {}
        try await Task.sleep(for: .milliseconds(50))
    }

    // MARK: New, Edit, Delete

    @Test @MainActor
    func `a new conversation gets no row: its info is records of its file, and an edit appends more`() async throws {
        try await Self.withArea("app-new") { area in
            let manager = ConversationManager.shared
            let conversation = manager.createNewConversation {
                $0.update(\.title, to: "Template")
                $0.update(\.icon, to: ConversationIcon.data(emoji: "🦊"))
            }
            let id = conversation.id
            #expect(sdb.conversationWith(identifier: id) == nil, "no row")
            #expect(Self.listed(id)?.title == "Template", "listed at once")
            #expect(manager.conversationExists(id))
            // Its session (made with it) opens off the main thread, then writes its system prompt.
            await ConversationSessionManager.shared.session(for: id).waitUntilOpen()
            try await DataAreaQueue.conversation(id).perform {}
            let package = FDConvStore.packageURL(conversationId: id, creation: conversation.creation, root: area.root)
            let made = try ConvArea.contents(package)
            #expect(ConversationInfo(contents: made) == ConversationInfo(title: "Template", icon: .emoji("🦊")))
            #expect(ConvArea.metas(made) == [[ConversationInfo.Key.iconEmoji: .string("🦊")]], "the emoji as the character, no picture")

            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            #expect(engine.store.packageURL == package)
            #expect(engine.store.info.title == "Template")

            manager.editConversation(identifier: id) {
                $0.update(\.title, to: "Renamed")
                $0.update(\.isFavorite, to: true)
            }
            #expect(Self.listed(id)?.title == "Renamed" && Self.listed(id)?.isFavorite == true, "the list at once")
            #expect(engine.store.info.title == "Renamed", "the open store at once")
            try await DataAreaQueue.conversation(id).perform {}
            let edited = try ConvArea.contents(package)
            #expect(edited.lines.count == made.lines.count + 2, "a title record and a meta record appended")
            #expect(ConvArea.metas(edited).last == [ConversationInfo.Key.isFavorite: .bool(true)], "only what changed")
            #expect(ConversationInfo(contents: edited) == ConversationInfo(title: "Renamed", icon: .emoji("🦊"), isFavorite: true))
            #expect(sdb.conversationWith(identifier: id) == nil)

            // An emoji picked for the icon is written as the emoji.
            manager.editConversation(identifier: id) { $0.update(\.icon, to: ConversationIcon.data(emoji: "🐼")) }
            try await DataAreaQueue.conversation(id).perform {}
            #expect(ConversationInfo(contents: try ConvArea.contents(package)).icon == .emoji("🐼"))

            // The conversation's own writes come back to its watcher: never read as another device's.
            try await Self.settle(id)
            #expect(engine.watcher != nil)
            #expect(engine.foreignReloads == 0)

            Self.close(id)
            let reopened = ConversationSessionManager.shared.session(for: id)
            await reopened.waitUntilOpen()
            #expect(reopened.engine?.store.info == ConversationInfo(title: "Renamed", icon: .emoji("🐼"), isFavorite: true))
            manager.deleteConversation(identifier: id)
            try await DataAreaQueue.conversation(id).perform {}
            #expect(!F.exists(package))
        }
    }

    @Test @MainActor
    func `a delete lists the conversation and writes its marker, without the main thread waiting`() async throws {
        try await Self.withArea("app-delete") { area in
            let manager = ConversationManager.shared
            let conversation = manager.createNewConversation { $0.update(\.title, to: "To delete") }
            let id = conversation.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            ConvTest.append(session, .user, "hello")
            session.save()
            let engine = try #require(session.engine)
            let package = engine.store.packageURL
            #expect(F.exists(package))

            // The conversation's queue held up: the delete still returns, listed, off the list shown.
            let gate = DispatchSemaphore(value: 0)
            DataAreaQueue.conversation(id).enqueue { gate.wait() }
            manager.deleteConversation(identifier: id)
            let list = FDConvSession.pendingDeletionsURL(root: area.root)
            let marker = ConversationDeletion.markerURL(root: area.root, conversationId: id)
            #expect(FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [id.lowercased()])
            #expect(FDConvStore.pendingDeletions(in: list).first?.marked == true)
            #expect(!F.exists(marker) && F.exists(package))
            #expect(Self.listed(id) == nil && !manager.conversationExists(id))
            #expect(engine.store.isClosed)
            gate.signal()

            try await DataAreaQueue.conversation(id).perform {}
            guard case let .deletedAt(ms)? = ConversationDeletion.marker(at: marker) else {
                Issue.record("no marker")
                return
            }
            #expect(ms != .max && ms > F.creationMs)
            #expect(!F.exists(package))
            #expect(FDConvStore.pendingDeletions(in: list).isEmpty)
            #expect(sdb.conversationWith(identifier: id) == nil, "no row marked: there was none")

            // Opened again (a link to it): it is not made again.
            #expect(throws: FDConvStore.StoreError.conversationDeleted(id.lowercased())) {
                _ = try FDConvStore.open(conversationId: id, creation: conversation.creation, root: area.root, storage: sdb)
            }
            #expect(!F.exists(package))
        }
    }

    // MARK: The Watcher

    @Test @MainActor
    func `what another device appends is shown, and its title reaches the list`() async throws {
        try await Self.withArea("app-watcher") { area in
            let manager = ConversationManager.shared
            let conversation = manager.createNewConversation { $0.update(\.title, to: "Watched") }
            let id = conversation.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            ConvTest.append(session, .user, "from here")
            session.save()
            let engine = try #require(session.engine)
            let watcher = try #require(engine.watcher)
            #expect(watcher.presentedItemOperationQueue !== OperationQueue.main, "its own queue, never the main one")
            #expect(watcher.presentedItemOperationQueue.maxConcurrentOperationCount == 1)
            try await Self.settle(id)
            #expect(engine.foreignReloads == 0)
            let rowsBefore = session.messages.count

            // Another device's turn and title, as iCloud writes them: coordinated, into the package.
            let jsonl = ConversationPackage.jsonlURL(package: engine.store.packageURL)
            let leaf = engine.store.activeLeafId
            let now = ConversationTimestamp.milliseconds(of: Date()) + 1000
            let turn = ConvArea.user(FDConvStore.newId(), parent: leaf, ms: now, text: "from another device")
            let title = ConversationEntry(id: FDConvStore.newId(), parentId: turn.id, timestamp: ConversationTimestamp.string(milliseconds: now + 1), body: .sessionInfo(name: "Their title"))
            try await ConvTest.runOffMain {
                try DataAreaFiles.append(turn, to: jsonl)
                try DataAreaFiles.append(title, to: jsonl)
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { engine.store.tree.entry(id: title.id) != nil }
            try await ConvTest.waitUntil(timeout: .seconds(5)) { Self.listed(id)?.title == "Their title" }
            #expect(engine.foreignReloads >= 1)
            #expect(session.messages.count == rowsBefore + 1)
            #expect(session.messages.last?.document.contains("from another device") == true)
            #expect(engine.store.info.title == "Their title")

            // Our next write goes after theirs, and is not read back as a change.
            let reloads = engine.foreignReloads
            manager.editConversation(identifier: id) { $0.update(\.title, to: "Ours again") }
            try await Self.settle(id)
            #expect(engine.foreignReloads == reloads)
            #expect(ConversationInfo(contents: try ConvArea.contents(engine.store.packageURL)).title == "Ours again")

            manager.deleteConversation(identifier: id)
            try await DataAreaQueue.conversation(id).perform {}
        }
    }

    /// Another device's copy of the package (a conflict version) found when the conversation opens: merged into the
    /// file, and its turn shown.
    @Test @MainActor
    func `a conflict version found when the conversation opens is merged and shown`() async throws {
        try await Self.withArea("app-conflict") { area in
            let manager = ConversationManager.shared
            let id = F.newId()
            let creation = ConvArea.creation()
            let base = try F.jsonl(id: id, entries: ["m1"])
            let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m1", ms: F.creationMs + 10, text: "written here"), to: base)
            let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "m1", ms: F.creationMs + 20, text: "written there"), to: base)
            let package = ConversationPackage.packageURL(root: area.root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: ours, attachments: [:], to: package)
            let version = try ConversationConflictTests.version(area.sandbox, "1", jsonl: theirs, attachments: ["theirs.png": Data("theirs".utf8)])
            area.versions.add(version, of: package)
            manager.files.made(Conversation.inMemory(id: id, creation: creation), info: ConversationInfo())
            manager.scanAll()

            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { engine.store.tree.entry(id: "theirs") != nil }
            #expect(engine.store.tree.entry(id: "ours") != nil)
            #expect(area.versions.conflictVersions(of: package).isEmpty)
            #expect(area.versions.removedInsideCoordinatedWrites == [true])
            #expect(F.exists(ConversationPackage.attachmentURL(package: package, fileName: "theirs.png")))
            let expected = try ConversationMerge.merge([ours, theirs]).data
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == expected)
            #expect(engine.foreignReloads == 1)
            Self.close(id)
        }
    }

    // MARK: Not Downloaded

    @Test @MainActor
    func `a conversation not downloaded asks for it, shows the activity row, and opens once it is here`() async throws {
        try await Self.withArea("app-placeholder", iCloud: true) { area in
            let manager = ConversationManager.shared
            let id = F.newId()
            manager.files.made(Conversation.inMemory(id: id, creation: ConvArea.creation()), info: ConversationInfo(title: "Elsewhere"))
            manager.scanAll()
            let package = ConversationPackage.packageURL(root: area.root, conversationId: id, creationMilliseconds: F.creationMs)
            let placeholder = try F.placeholder(for: package)

            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let waiting = try #require(session.engine)
            #expect(waiting.isWaitingForDownload)
            #expect(area.downloads.all.contains(package.lastPathComponent), "its download is asked for")
            #expect(session.messages.isEmpty)
            #expect(F.exists(placeholder) && !F.exists(package), "nothing removed, nothing made in its place")
            ConversationDeletion.cleanUp(root: area.root)
            #expect(F.exists(placeholder), "the launch clean-up leaves it too")

            // iCloud brings it.
            try F.package(id: id, entries: ["m1"], root: area.root)
            try FileManager.default.removeItem(at: placeholder)
            try await ConvTest.waitUntil(timeout: .seconds(15)) { session.engine !== waiting }
            let opened = try #require(session.engine)
            #expect(!opened.isWaitingForDownload)
            #expect(opened.store.tree.entry(id: "m1") != nil)
            #expect(opened.watcher != nil)
            Self.close(id)
        }
    }

    // MARK: The Launch

    @Test @MainActor
    func `the launch lists the files: a conversation with no row is listed, a deleted one is not`() async throws {
        try await Self.withArea("app-listing") { area in
            let manager = ConversationManager.shared
            let kept = F.newId()
            let gone = F.newId()
            let keptMs = F.creationMs + 5000
            var file = try F.jsonl(id: kept, entries: [], creationMs: keptMs)
            for (index, record) in ConversationInfo(title: "From the file", icon: .emoji("🐼"), isFavorite: true).records(parentId: nil).enumerated() {
                let entry = ConversationEntry(id: record.id, parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: keptMs + 1 + Int64(index)), body: record.body)
                file = try ConversationFileWriter.appending(entry, to: file)
            }
            try ConversationPackage.write(jsonl: file, attachments: [:], to: ConversationPackage.packageURL(root: area.root, conversationId: kept, creationMilliseconds: keptMs))
            try F.package(id: gone, entries: ["m1"], root: area.root, creationMs: F.creationMs + 6000)
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: area.root, conversationId: gone), deletedAt: .max)

            let indexURL = ConversationIndex.defaultFileURL(for: area.area)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.area.identity)
            let reconciler = ConversationIndexReconciler(area: area.area, index: index)
            let (entries, deletedIds) = try await ConvTest.runOffMain {
                _ = reconciler.reconcileNow()
                return (try index.allEntries(), try index.allDeletedIds())
            }
            defer {
                reconciler.stopAndWait()
                index.close()
            }
            #expect(entries.map(\.id) == [kept])
            #expect(deletedIds == [gone])
            manager.files.adopt(indexEntries: entries, deletedIds: deletedIds, pendingEdits: []) { manager.scanAll() }
            let shown = try #require(Self.listed(kept))
            #expect(shown.title == "From the file" && shown.isFavorite)
            #expect(ConversationIcon.emoji(of: shown.icon) == "🐼")
            #expect(shown.creation == ConvArea.creation(keptMs))
            #expect(sdb.conversationWith(identifier: kept) == nil)
            #expect(manager.conversationExists(kept) && !manager.conversationExists(gone))
            #expect(Self.listed(gone) == nil)

            // Opened: its file, by the creation time the header gave.
            let session = ConversationSessionManager.shared.session(for: kept)
            await session.waitUntilOpen()
            #expect(session.engine?.store.info.title == "From the file")
            Self.close(kept)
        }
    }

    // MARK: Switch Off

    @Test @MainActor
    func `with the switch off a new conversation is a row as before, and nothing goes into the data area`() async throws {
        try await Self.withArea("app-switch-off") { area in
            ConversationSessionManager.usesConversationFile = { false }
            let manager = ConversationManager.shared
            #expect(manager.dataAreaConversationsRoot() == nil)
            let conversation = manager.createNewConversation { $0.update(\.title, to: "Switch off") }
            #expect(sdb.conversationWith(identifier: conversation.id) != nil)
            let rows = sdb.conversationList()
            #expect(manager.files.merging(rows: rows).map(\.id) == rows.map(\.id))
            manager.editConversation(identifier: conversation.id) { $0.update(\.title, to: "Still a row") }
            #expect(sdb.conversationWith(identifier: conversation.id)?.title == "Still a row")
            manager.deleteConversation(identifier: conversation.id)
            #expect(FDConvStore.packages(root: area.root).isEmpty)
            #expect(DataAreaItems.list(in: area.area.deletedURL).isEmpty)
        }
    }
}
