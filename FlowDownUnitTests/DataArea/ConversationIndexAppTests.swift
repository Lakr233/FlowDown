import AppIntents
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 4, in the app:
/// - Not-downloaded conversations listed with date + downloading state, newest-to-oldest background download requests,
///   title filling in once downloaded.
/// - Rename / icon / favourite on a not-downloaded conversation survives relaunch in `Local/` and writes to the package
///   once downloaded, deleting the local record only after write succeeds (Ato 5738 item 1).
/// - Write failure on an open conversation retries and reloads from file + reverts UI (Ato 5738 item 1).
/// - Warm launch with slowed data area populates first screen and previews from `index.sqlite` with ZERO `.fdconv`
///   package reads before first selection (Ato 5738 item 2).
/// - Lookups by id (Shortcuts, `ScriptConversationAPI`, `ConversationIntents` incl. template creation, links) find
///   new-path conversations with no DB row.
/// - Switch off keeps 5.x behavior unchanged.
/// Every test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct ConversationIndexAppTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures

    @MainActor
    private static func listed(_ id: Conversation.ID) -> Conversation? {
        ConversationManager.shared.conversations.value.lazy.map(\.value).first { $0.id == id }
    }

    /// Runs `body` with a sandbox data area installed as the app's data area and restores all global hooks afterwards.
    @MainActor
    private static func withAppArea(
        _ label: String,
        iCloud: Bool = false,
        _ body: @MainActor (DataAreaSandbox, any DataArea, DataAreaNotes<String>) async throws -> Void,
    ) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let downloads = DataAreaNotes<String>()
        let area: any DataArea = iCloud
            ? try ConvArea.iCloudArea(sandbox, downloads: downloads)
            : try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalAccessProbe = DataAreaFiles.accessProbe
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        ConversationManager.prepareDataAreaAtLaunch = {}
        ConversationManager.makePackageScanner = nil
        await ConversationManager.shared.files.resetAndStopReconciler()

        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaFiles.accessProbe = originalAccessProbe
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            ConversationManager.shared.files.activeReconciler?.stopAndWait()
            ConversationManager.shared.files.reset()
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            ConversationManager.shared.scanAll()
        }

        try await body(sandbox, area, downloads)
        await ConversationManager.shared.files.resetAndStopReconciler()
    }

    // MARK: 1. Not-Downloaded Conversation Listed With Date + Downloading State, Arrives -> Title Fills In

    @Test @MainActor
    func `not-downloaded packages list with date and downloading state, request downloads newest to oldest, and fill title on arrival`() async throws {
        try await Self.withAppArea("app-not-downloaded", iCloud: true) { _, area, downloads in
            let root = area.conversationsURL
            let olderId = F.newId()
            let newerId = F.newId()
            let olderMs: Int64 = 1_765_000_000_000
            let newerMs: Int64 = 1_765_500_000_000
            let olderPkg = ConversationPackage.packageURL(root: root, conversationId: olderId, creationMilliseconds: olderMs)
            let newerPkg = ConversationPackage.packageURL(root: root, conversationId: newerId, creationMilliseconds: newerMs)
            let olderPlaceholder = try F.placeholder(for: olderPkg)
            let newerPlaceholder = try F.placeholder(for: newerPkg)

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            let olderRel = try #require(FDConvStore.relativePath(ofPackage: olderPkg, root: root))
            let newerRel = try #require(FDConvStore.relativePath(ofPackage: newerPkg, root: root))
            let olderPlaceholderId = ConversationIndex.placeholderId(forPackagePath: olderRel)
            let newerPlaceholderId = ConversationIndex.placeholderId(forPackagePath: newerRel)

            let shownNewer = try #require(Self.listed(newerPlaceholderId))
            let shownOlder = try #require(Self.listed(olderPlaceholderId))
            #expect(manager.isConversationDownloading(newerPlaceholderId))
            #expect(manager.isConversationDownloading(olderPlaceholderId))
            let expectedDateTitle = ConversationFileList.placeholderDateTitle(
                for: Date(timeIntervalSince1970: TimeInterval((newerMs / 1000) * 1000) / 1000),
            )
            #expect(shownNewer.title == expectedDateTitle, "untitled not-downloaded row shows its creation date")

            // Verify sidebar cell renders date + "Downloading from iCloud" subtitle without touching the package.
            let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
            cell.use(shownNewer)
            #expect(cell.titleLabel.text == expectedDateTitle)
            #expect(cell.subtitleLabel.isHidden == false)
            #expect(cell.subtitleLabel.text == String(localized: "Downloading from iCloud"))
            #expect(!cell.titleLabel.text!.contains(" · "), "no middle-dot in UI text")
            #expect(!cell.subtitleLabel.text!.contains(" · "), "no middle-dot in UI text")

            // Verify newest-to-oldest background download requests and that placeholders are never removed.
            try await ConvTest.waitUntil(timeout: .seconds(15)) { downloads.all.count >= 2 }
            #expect(downloads.all.prefix(2) == [newerPkg.lastPathComponent, olderPkg.lastPathComponent], "downloads requested newest to oldest")
            #expect(F.exists(olderPlaceholder) && F.exists(newerPlaceholder), "placeholders are never deleted")

            // Newer package arrives from iCloud -> title fills in and downloading state clears without relaunch.
            try ConversationIndexTests.writeConversation(
                id: newerId, title: "Arrived From iCloud", icon: .emoji("☁️"),
                messages: [("u1", "user", "synced prompt"), ("a1", "assistant", "synced answer")],
                creationMs: newerMs, root: root,
            )
            try FileManager.default.removeItem(at: newerPlaceholder)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(newerId)?.title == "Arrived From iCloud"
            }
            #expect(Self.listed(newerPlaceholderId) == nil, "placeholder row replaced by real id")
            #expect(!manager.isConversationDownloading(newerId))
            #expect(shownOlder.id == olderPlaceholderId && manager.isConversationDownloading(olderPlaceholderId))

            let arrived = try #require(Self.listed(newerId))
            cell.use(arrived)
            #expect(cell.titleLabel.text == "Arrived From iCloud")
            #expect(cell.subtitleLabel.isHidden == true)

            let recent = manager.recentConversations().first { $0.conversation.id == newerId }
            #expect(recent?.messagePreview == "synced answer", "preview comes straight from index")
        }
    }

    // MARK: 2. Rename & Favourite Not-Downloaded Conversation Survives Relaunch, Writes On Download (Ato 5738 Item 1)

    @Test @MainActor
    func `rename, icon, and favourite on a not-downloaded conversation survive relaunch and flush to file on download`() async throws {
        try await Self.withAppArea("app-not-downloaded-edit", iCloud: true) { _, area, downloads in
            let root = area.conversationsURL
            let id = F.newId()
            let creationMs = F.creationMs + 5000
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: package)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let placeholderId = ConversationIndex.placeholderId(forPackagePath: relPath)

            let scanner1 = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in scanner1 }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            #expect(manager.isConversationDownloading(placeholderId))

            // Rename, pick emoji icon, and favourite while still not downloaded.
            manager.editConversation(identifier: placeholderId) {
                $0.update(\.title, to: "Edited Before Download")
                $0.update(\.icon, to: ConversationIcon.data(emoji: "🚀"))
                $0.update(\.isFavorite, to: true)
            }
            #expect(Self.listed(placeholderId)?.title == "Edited Before Download")
            #expect(Self.listed(placeholderId)?.isFavorite == true)
            #expect(ConversationIcon.emoji(of: Self.listed(placeholderId)!.icon) == "🚀")

            try await DataAreaQueue.conversation(placeholderId).perform {}
            let pendingFile = PendingConversationEdits.fileURL(root: root)
            #expect(F.exists(pendingFile), "edit recorded in Local/")
            #expect(!DataAreaRegistry.isInside(pendingFile, folder: area.rootURL), "never inside the data area")
            #expect(downloads.all.contains(package.lastPathComponent), "download requested")

            // Simulate app relaunch while package is STILL not downloaded!
            await manager.files.resetAndStopReconciler()
            let scanner2 = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in scanner2 }
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            let afterRelaunch = try #require(Self.listed(placeholderId))
            #expect(afterRelaunch.title == "Edited Before Download", "renamed title survives relaunch while still downloading")
            #expect(afterRelaunch.isFavorite == true, "favourite survives relaunch while still downloading")
            #expect(ConversationIcon.emoji(of: afterRelaunch.icon) == "🚀", "icon survives relaunch while still downloading")
            #expect(manager.isConversationDownloading(placeholderId))
            #expect(F.exists(pendingFile), "local record kept until package arrives and write succeeds")

            // Package arrives from iCloud -> records written into conversation.jsonl and local record removed!
            try ConversationIndexTests.writeConversation(
                id: id, title: "Old Remote Title", isFavorite: false,
                messages: [("u1", "user", "remote message")], creationMs: creationMs, root: root,
            )
            try FileManager.default.removeItem(at: placeholder)
            scanner2.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(id) != nil && !F.exists(pendingFile)
            }
            let finalListed = try #require(Self.listed(id))
            #expect(finalListed.title == "Edited Before Download")
            #expect(finalListed.isFavorite == true)
            #expect(ConversationIcon.emoji(of: finalListed.icon) == "🚀")
            #expect(!manager.isConversationDownloading(id))
            #expect(!F.exists(pendingFile), "local record removed after successful write")

            let fileInfo = ConversationInfo(contents: try ConvArea.contents(package))
            #expect(fileInfo.title == "Edited Before Download", "rename record is in conversation.jsonl")
            #expect(fileInfo.icon == .emoji("🚀"), "icon record is in conversation.jsonl")
            #expect(fileInfo.isFavorite == true, "favourite record is in conversation.jsonl")
        }
    }

    // MARK: 3. Open Conversation Write Failure Reloads From File + Reverts Sidebar (Ato 5738 Item 1)

    @Test @MainActor
    func `write failure on an open conversation retries and reloads store and sidebar from file`() async throws {
        try await Self.withAppArea("app-open-write-fail") { _, area, _ in
            let manager = ConversationManager.shared
            let conv = manager.createNewConversation {
                $0.update(\.title, to: "Stable Title")
                $0.update(\.isFavorite, to: false)
            }
            let id = conv.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            try await DataAreaQueue.conversation(id).perform {}
            let engine = try #require(session.engine)
            #expect(engine.store.info.title == "Stable Title")

            let originalRetryCount = FDConvStore.asyncWriteRetryCount
            let originalRetryDelay = FDConvStore.asyncWriteRetryDelay
            let originalHook = FDConvStore.beforeAsyncFileWrite
            FDConvStore.asyncWriteRetryCount = 1
            FDConvStore.asyncWriteRetryDelay = 0.01
            let attempts = DataAreaNotes<Int>()
            FDConvStore.beforeAsyncFileWrite = { convId, attempt in
                guard convId == id.lowercased() else { return }
                attempts.add(attempt)
                throw CocoaError(.fileWriteVolumeReadOnly)
            }
            defer {
                FDConvStore.asyncWriteRetryCount = originalRetryCount
                FDConvStore.asyncWriteRetryDelay = originalRetryDelay
                FDConvStore.beforeAsyncFileWrite = originalHook
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }

            manager.editConversation(identifier: id) {
                $0.update(\.title, to: "Lost Write Title")
                $0.update(\.isFavorite, to: true)
            }
            #expect(Self.listed(id)?.title == "Lost Write Title")

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                attempts.all.count >= 2 && engine.store.info.title == "Stable Title" && Self.listed(id)?.title == "Stable Title"
            }
            #expect(attempts.all == [1, 2], "write retried at least once")
            #expect(engine.store.info.isFavorite != true)
            #expect(Self.listed(id)?.isFavorite == false, "sidebar reverted to what is actually in the file")
            let onDisk = ConversationInfo(contents: try ConvArea.contents(engine.store.packageURL))
            #expect(onDisk.title == "Stable Title" && onDisk.isFavorite != true)
        }
    }

    // MARK: 4. Warm Launch With Slowed Data Area: Zero Package Reads Before First Selection (Ato 5738 Item 2)

    @Test @MainActor
    func `warm launch with slowed data area serves first screen and previews from index with zero package reads before first selection`() async throws {
        try await Self.withAppArea("app-warm-launch") { _, area, _ in
            let root = area.conversationsURL
            let id1 = F.newId()
            let id2 = F.newId()
            let nowMs = ConversationTimestamp.milliseconds(of: Date())
            let ms1 = nowMs + 10_000
            let ms2 = nowMs + 20_000
            try ConversationIndexTests.writeConversation(
                id: id1, title: "Older Indexed", icon: .emoji("📘"), isFavorite: false,
                messages: [("u1", "user", "first"), ("a1", "assistant", "Older preview text")],
                creationMs: ms1, root: root,
            )
            try ConversationIndexTests.writeConversation(
                id: id2, title: "Newest Indexed", icon: .emoji("🌟"), isFavorite: true,
                messages: [("u2", "user", "second"), ("a2", "assistant", "Newest preview text")],
                creationMs: ms2, root: root,
            )

            // Pre-populate index.sqlite (simulating a previous launch).
            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let prebuilt = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            let preReconciler = ConversationIndexReconciler(area: area, index: prebuilt)
            _ = preReconciler.reconcileNow(progressive: true)
            preReconciler.stopAndWait()
            prebuilt.close()

            // Slow the data area heavily and probe every coordinated file access.
            let accessedURLs = DataAreaNotes<String>()
            DataAreaQueue.forbidsMainThreadWaits = true
            DataAreaFiles.coordinationDelay = 1.0
            DataAreaFiles.accessProbe = { url in accessedURLs.add(url.path) }

            let manager = ConversationManager.shared
            var selectedAtFirstScreen: Conversation.ID?
            var packageReadsBeforeSelection: [String] = []
            let selectionView = ConversationSelectionView()

            let launchStart = ContinuousClock.now
            ConversationManager.listConversationFilesAtLaunch()
            let selectionDone = ConvTest.Flag()
            manager.whenConversationFilesListed {
                packageReadsBeforeSelection = accessedURLs.all.filter {
                    $0.contains(".\(ConversationFileFormat.packageExtension)") || $0.hasSuffix(ConversationFileFormat.jsonlFileName)
                }
                selectedAtFirstScreen = manager.conversations.value.keys.first
                selectionDone.value = true
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { selectionDone.value }
            let elapsed = ConversationFixtureTests.seconds(launchStart)

            #expect(packageReadsBeforeSelection.isEmpty, "ZERO package reads before first selection (saw: \(packageReadsBeforeSelection))")
            #expect(elapsed < 0.8, "warm launch served from index in \(elapsed)s without hitting 1.0s data-area delay")
            #expect(selectedAtFirstScreen == id2, "newest conversation ready for first selection")
            #expect(Self.listed(id2)?.title == "Newest Indexed" && Self.listed(id2)?.isFavorite == true)
            #expect(Self.listed(id1)?.title == "Older Indexed")

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                !selectionView.loadingIndicator.isAnimating && Set(selectionView.dataSource.snapshot().itemIdentifiers).isSuperset(of: [id1, id2])
            }

            // Previews read straight from the index without reading packages or DB.
            let recents = manager.recentConversations()
            #expect(recents.first { $0.conversation.id == id2 }?.messagePreview == "Newest preview text")
            #expect(recents.first { $0.conversation.id == id1 }?.messagePreview == "Older preview text")
        }
    }

    // MARK: 5. Lookups By ID Find New-Path Conversations With No DB Row

    @Test @MainActor
    func `intent, script, and link lookups by id find a new-path conversation with no database row`() async throws {
        try await Self.withAppArea("app-lookups") { _, area, _ in
            let root = area.conversationsURL
            let id = F.newId()
            let creationMs = F.creationMs + 30_000
            try ConversationIndexTests.writeConversation(
                id: id, title: "Rowless Lookup Target", icon: .emoji("🔎"), isFavorite: true, autoRename: false,
                messages: [("u1", "user", "hello lookup"), ("a1", "assistant", "found by id")],
                creationMs: creationMs, root: root,
            )

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            #expect(sdb.conversationWith(identifier: id) == nil, "no DB row exists")
            #expect(manager.conversationExists(id))
            #expect(manager.conversation(identifier: id)?.title == "Rowless Lookup Target")
            #expect(manager.lookupConversation(identifier: id)?.title == "Rowless Lookup Target")

            // 1. ScriptConversationAPI.read (runs off main thread!) finds the row-less conversation by id.
            let scriptResult: [String: Any] = try await Task.detached {
                let api = ScriptConversationAPI(currentID: nil)
                return try api.read([id])
            }.value
            #expect(scriptResult["id"] as? String == id)
            #expect(scriptResult["title"] as? String == "Rowless Lookup Target")
            #expect(scriptResult["favorite"] as? Bool == true)

            // 2. ShortcutsEntities.ConversationQuery.entities(for:) finds the row-less conversation by id.
            let entities = try await ShortcutsEntities.ConversationQuery().entities(for: [id])
            #expect(entities.map(\.id) == [id])
            #expect(entities.first?.title == "Rowless Lookup Target")

            // 3. FillConversationMessageIntent finds the row-less conversation by id.
            let fillIntent = STTest.make(FillConversationMessageIntent()) {
                $0.conversation = ShortcutsEntities.ConversationEntity(id: id, title: "Rowless Lookup Target")
                $0.text = "Filled via shortcut"
            }
            _ = try await fillIntent.perform()
            #expect(manager.getRichEditorObject(identifier: id)?.text == "Filled via shortcut")
            manager.setRichEditorObject(identifier: id, nil)

            // 4. ShowConversationIntent finds and selects the row-less conversation by id.
            let showIntent = STTest.make(ShowConversationIntent()) {
                $0.conversation = ShortcutsEntities.ConversationEntity(id: id, title: "Rowless Lookup Target")
            }
            _ = try await showIntent.perform()
            #expect(ChatSelection.shared.latestSelection.identifier == id)

            // 5. GetConversationContentIntent resolves the row-less conversation and reads its .fdconv content (Ato 5757 L3).
            let latestReply = try await STTest.make(GetConversationContentIntent()) {
                $0.conversation = ShortcutsEntities.ConversationEntity(id: id, title: "Rowless Lookup Target")
                $0.mode = .latestReply
            }.perform().value
            #expect(latestReply == "found by id")
            let fullTranscript = try #require(try await STTest.make(GetConversationContentIntent()) {
                $0.conversation = ShortcutsEntities.ConversationEntity(id: id, title: "Rowless Lookup Target")
                $0.mode = .fullTranscript
            }.perform().value)
            #expect(fullTranscript.contains("# Rowless Lookup Target"))
            #expect(fullTranscript.contains("hello lookup") && fullTranscript.contains("found by id"))

            // 6. CreateNewConversationIntent with a ChatTemplate creates a row-less new-path conversation and finds it
            //    by id (impl-report-c3 open point 1, ConversationIntents ~:250), immediately followed by
            //    GetConversationContentIntent, ContinueConversationIntent, and GetLatestConversationDetailsIntent (Ato 5757 L3).
            let template = ChatTemplate(
                name: "Test Template",
                avatar: ConversationIcon.data(emoji: "🧪"),
                prompt: "Be concise.",
                inheritApplicationPrompt: true,
            )
            ChatTemplateManager.shared.addTemplate(template)
            defer { ChatTemplateManager.shared.remove(for: template.id) }
            try await STTest.withNoGuideMessage {
                let snapshot = STTest.snapshot(
                    cloudModels: [STTest.cloudModel(id: "c4-shortcut-model", identifier: "fast-1", name: "Fast Model")],
                    defaultModel: "c4-shortcut-model",
                )
                try await STTest.withSnapshot(snapshot) {
                    let createIntent = STTest.make(CreateNewConversationIntent()) {
                        $0.template = ShortcutsEntities.ChatTemplateEntity(template: template)
                        $0.model = .init(id: "c4-shortcut-model", displayName: "Fast Model", source: .cloud)
                        $0.title = "From Template On New Path"
                        $0.switchToConversation = false
                    }
                    let createdEntity = try #require(try await createIntent.perform().value)
                    let createdId = createdEntity.id
                    defer {
                        ConversationDataAreaSessionTests.close(createdId)
                        try? DataAreaQueue.conversation(createdId).run {}
                    }
                    #expect(sdb.conversationWith(identifier: createdId) == nil, "template conversation on new path has no DB row")
                    #expect(manager.conversation(identifier: createdId)?.title == "From Template On New Path")

                    // Immediately calling GetConversationContentIntent finds the conversation (throws no-replies, NOT not-found).
                    await #expect(throws: ShortcutUtilitiesError.conversationHasNoReplies) {
                        _ = try await STTest.make(GetConversationContentIntent()) {
                            $0.conversation = createdEntity
                            $0.mode = .latestReply
                        }.perform()
                    }

                    // ContinueConversationIntent -> GetConversationContentIntent + GetLatestConversationDetailsIntent.
                    let deps = STTest.dependencies(defaultModelID: "c4-shortcut-model", responseText: "Template shortcut reply")
                    try await STTest.withDependencies(deps) {
                        _ = try await STTest.make(ContinueConversationIntent()) {
                            $0.conversation = createdEntity
                            $0.message = "Shortcut question"
                        }.perform()
                    }
                    let createdReply = try await STTest.make(GetConversationContentIntent()) {
                        $0.conversation = createdEntity
                        $0.mode = .latestReply
                    }.perform().value
                    #expect(createdReply == "Template shortcut reply")
                    let latestDetails = try #require(try await GetLatestConversationDetailsIntent().perform().value)
                    #expect(latestDetails.contains("# From Template On New Path"))
                    #expect(latestDetails.contains("Shortcut question") && latestDetails.contains("Template shortcut reply"))
                }
            }

            // 7. Link lookup finds the row-less conversation.
            #expect(FlowDownLinkRouter.conversationExists(id))
            ConversationDataAreaSessionTests.close(id)
            try await DataAreaQueue.conversation(id).perform {}
        }
    }

    // MARK: 6. Switch Off: 5.x Unchanged

    @Test @MainActor
    func `with switch off index and downloading state are unused and 5x behavior is unchanged`() async throws {
        try await Self.withAppArea("app-switch-off-c4") { _, area, _ in
            ConversationSessionManager.usesConversationFile = { false }
            let manager = ConversationManager.shared
            let conv = manager.createNewConversation { $0.update(\.title, to: "Legacy 5x") }
            defer { manager.deleteConversation(identifier: conv.id) }

            #expect(sdb.conversationWith(identifier: conv.id)?.title == "Legacy 5x")
            #expect(!manager.isConversationDownloading(conv.id))
            #expect(manager.files.lastMessagePreview(for: conv.id).found == false)
            let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
            cell.use(conv)
            #expect(cell.titleLabel.text == "Legacy 5x")
            #expect(cell.subtitleLabel.isHidden == true)
            #expect(FDConvStore.packages(root: area.conversationsURL).isEmpty)
        }
    }
}
