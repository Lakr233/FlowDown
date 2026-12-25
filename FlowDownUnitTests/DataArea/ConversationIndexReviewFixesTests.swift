import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 4.1: regression tests for every High (H1-H4), Medium (M1-M4), and Low (L1) finding in Ato 5768's
/// review of commit 4 (`585a593e`). Every test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct ConversationIndexReviewFixesTests {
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
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalAccessProbe = DataAreaFiles.accessProbe
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        ConversationManager.makePackageScanner = nil
        await ConversationManager.shared.files.resetAndStopReconciler()

        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaFiles.accessProbe = originalAccessProbe
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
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

    // MARK: Group 1 — H1: Deleting a Not-Downloaded Placeholder Conversation

    @Test @MainActor
    func `deleting a placeholder hides immediately, writes no nested Deleted path, writes real UUID marker with original deletedAt on download, and never resurrects`() async throws {
        try await Self.withAppArea("c41-h1-placeholder-delete", iCloud: true) { _, area, downloads in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs = F.creationMs + 10_000
            let package = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: package)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let placeholderId = ConversationIndex.placeholderId(forPackagePath: relPath)

            // Defensive guard: ConversationDeletion.writeMarker and delete reject placeholder or slashed ids.
            #expect(throws: ConversationDeletion.DeletionError.self) {
                try ConversationDeletion.writeMarker(
                    at: ConversationDeletion.markerURL(root: root, conversationId: placeholderId),
                    deletedAt: creationMs + 5000,
                )
            }
            #expect(throws: ConversationDeletion.DeletionError.self) {
                try ConversationDeletion.writeMarker(
                    at: ConversationDeletion.markerURL(root: root, conversationId: "nested/conversation-id"),
                    deletedAt: creationMs + 5000,
                )
            }
            #expect(throws: ConversationDeletion.DeletionError.self) {
                try ConversationDeletion.delete(
                    conversationId: placeholderId,
                    package: package,
                    root: root,
                    deletedAt: creationMs + 5000,
                )
            }
            #expect(DataAreaItems.list(in: area.deletedURL).isEmpty, "rejected marker writes leave Deleted/ clean")

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(placeholderId) != nil }
            #expect(Self.listed(placeholderId) != nil && manager.isConversationDownloading(placeholderId))

            // Observe every published sidebar snapshot after deletion so we assert neither placeholder nor realId ever flashes back.
            let seenAfterDelete = DataAreaNotes<Set<String>>()
            var cancellable: AnyCancellable?

            // Delete the not-downloaded placeholder.
            manager.deleteConversation(identifier: placeholderId)
            cancellable = manager.conversations.sink { map in
                seenAfterDelete.add(Set(map.keys))
            }
            defer { cancellable?.cancel() }

            #expect(Self.listed(placeholderId) == nil, "placeholder hidden immediately from sidebar")
            let pendingListURL = FDConvStore.pendingDeletionsURL(root: root)
            let pendingEntries = FDConvStore.pendingDeletions(in: pendingListURL)
            #expect(pendingEntries.count == 1)
            let pendingEntry = try #require(pendingEntries.first)
            #expect(pendingEntry.isPlaceholder && pendingEntry.package == relPath)
            let originalDeletedAt = try #require(pendingEntry.deletedAt)

            // Deleted/ MUST have no nested directories and no fdconv-pending: entries.
            try await DataAreaQueue.conversation(placeholderId).perform {}
            try await ConvTest.waitUntil(timeout: .seconds(15)) { downloads.all.contains(package.lastPathComponent) }
            let deletedEntriesBefore = DataAreaItems.list(in: area.deletedURL)
            #expect(deletedEntriesBefore.isEmpty, "no marker written with placeholder id")
            if let reconciler = manager.files.activeReconciler {
                await reconciler.waitUntilIdle()
            }
            #expect(try manager.files.activeIndex?.entry(id: placeholderId) == nil)
            #expect(try manager.files.activeIndex?.allDeletedIds().contains(placeholderId) != true)

            // Package finishes downloading with records older than originalDeletedAt -> reconciler finalizes delete!
            try ConversationIndexTests.writeConversation(
                id: realId,
                title: "Must Never Surface",
                messages: [("u1", "user", "old message before delete")],
                creationMs: creationMs,
                root: root,
            )
            try FileManager.default.removeItem(at: placeholder)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))

            let realMarker = ConversationDeletion.markerURL(root: root, conversationId: realId)
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                F.exists(realMarker) && !F.exists(package) && FDConvStore.pendingDeletions(in: pendingListURL).isEmpty
            }

            // Verify Deleted/ has ONLY the flat real UUID marker with originalDeletedAt, and zero subdirectories.
            let deletedItems = DataAreaItems.list(in: area.deletedURL)
            #expect(deletedItems.count == 1)
            #expect(deletedItems.first?.isDirectory == false && deletedItems.first?.name == realId)
            #expect(ConversationDeletion.marker(at: realMarker) == .deletedAt(originalDeletedAt))
            #expect(!F.exists(package), "downloaded package removed")
            #expect(Self.listed(realId) == nil && Self.listed(placeholderId) == nil)
            for snapshot in seenAfterDelete.all {
                #expect(!snapshot.contains(placeholderId) && !snapshot.contains(realId), "deleted placeholder must never surface in UI")
            }

            // Even if another device syncs the old package back later (timestamps <= originalDeletedAt), it must not resurrect.
            try ConversationIndexTests.writeConversation(
                id: realId,
                title: "Stale Sync Copy",
                messages: [("u1", "user", "old message")],
                creationMs: creationMs,
                root: root,
            )
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            if let reconciler = manager.files.activeReconciler {
                await reconciler.waitUntilIdle()
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(Self.listed(realId) == nil && manager.conversation(identifier: realId) == nil)
            let cleaned = ConversationDeletion.cleanUp(root: root)
            #expect(cleaned.removed.map(\.lastPathComponent) == [package.lastPathComponent] && !F.exists(package))
        }
    }

    // MARK: Group 2 — H2: Undownloaded Deletion Marker Deferred + Post-Delete Resurrection (Warm Launch & Live)

    @Test @MainActor
    func `undownloaded deletion marker is not prematurely hidden and post-delete reply resurrects conversation on warm launch and live running`() async throws {
        try await Self.withAppArea("c41-h2-markers-resurrection", iCloud: true) { _, area, downloads in
            let root = area.conversationsURL
            let creationMs = F.creationMs + 20_000

            // Part 1: Undownloaded deletion marker -> NOT hidden prematurely, download requested instead.
            let pendingMarkerId = F.newId()
            try ConversationIndexTests.writeConversation(
                id: pendingMarkerId,
                title: "Marker Not Downloaded Yet",
                messages: [("u1", "user", "still visible")],
                creationMs: creationMs,
                root: root,
            )
            let markerURL = ConversationDeletion.markerURL(root: root, conversationId: pendingMarkerId)
            let markerPlaceholder = try F.placeholder(for: markerURL)

            let localDiscovery = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL)
            #expect(!localDiscovery.deletedIds.contains(pendingMarkerId), "undownloaded marker excluded from deletedIds")
            #expect(localDiscovery.undownloadedDeletedIds.contains(pendingMarkerId), "undownloaded marker tracked separately")

            let scanner1 = ConversationIndexTests.FakeScanner(localDiscovery)
            ConversationManager.makePackageScanner = { _ in scanner1 }
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            #expect(Self.listed(pendingMarkerId)?.title == "Marker Not Downloaded Yet", "conversation stays visible while marker is not downloaded")
            try await ConvTest.waitUntil(timeout: .seconds(15)) { downloads.all.contains(pendingMarkerId) }

            // Once the deletion marker downloads (no newer records), the conversation is hidden.
            let deletedAt1 = creationMs + 50_000
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: deletedAt1)
            try FileManager.default.removeItem(at: markerPlaceholder)
            scanner1.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { Self.listed(pendingMarkerId) == nil }

            // Part 2: Live-running resurrection — another device appends a newer reply after deletedAt while app is running.
            let pkg1 = ConversationPackage.packageURL(root: root, conversationId: pendingMarkerId, creationMilliseconds: creationMs)
            let jsonl1 = ConversationPackage.jsonlURL(package: pkg1)
            let liveReply = ConversationEntry(
                id: F.newId(),
                parentId: "u1",
                timestamp: ConversationTimestamp.string(milliseconds: deletedAt1 + 5000),
                body: .message(.assistant(PIAssistantMessage(
                    content: [.text(PITextContent(text: "Resurrected live from another device"))],
                    api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                    timestamp: deletedAt1 + 5000,
                ))),
            )
            try DataAreaFiles.append(liveReply, to: jsonl1)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: jsonl1.path)
            scanner1.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(pendingMarkerId) != nil && !F.exists(markerURL)
            }
            #expect(Self.listed(pendingMarkerId)?.title == "Marker Not Downloaded Yet", "resurrected conversation reappears live in sidebar")
            #expect(!F.exists(markerURL), "deletion marker removed on live resurrection")
            let livePreview = manager.recentConversations().first { $0.conversation.id == pendingMarkerId }?.messagePreview
            #expect(livePreview == "Resurrected live from another device")

            // Part 3: Warm-launch resurrection — delete marker cached in index.sqlite, then newer reply arrives before warm launch.
            let warmId = F.newId()
            let warmMs = creationMs + 5000
            let warmPkg = try ConversationIndexTests.writeConversation(
                id: warmId,
                title: "Warm Launch Resurrection",
                messages: [("u2", "user", "before delete")],
                creationMs: warmMs,
                root: root,
            )
            let warmDeletedAt = warmMs + 10_000
            let warmMarker = ConversationDeletion.markerURL(root: root, conversationId: warmId)
            try ConversationDeletion.writeMarker(at: warmMarker, deletedAt: warmDeletedAt)
            scanner1.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            if let reconciler = manager.files.activeReconciler {
                await reconciler.waitUntilIdle()
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                (try? manager.files.activeIndex?.allDeletedIds().contains(warmId)) == true
            }
            #expect(Self.listed(warmId) == nil)

            // Shut down cleanly (index.sqlite stays valid on disk with warmId in deleted_markers).
            await manager.files.resetAndStopReconciler()

            // Before relaunch, another device writes a newer reply after warmDeletedAt while warmMarker is still on disk.
            let warmJsonl = ConversationPackage.jsonlURL(package: warmPkg)
            let warmReply = ConversationEntry(
                id: F.newId(),
                parentId: "u2",
                timestamp: ConversationTimestamp.string(milliseconds: warmDeletedAt + 5000),
                body: .message(.assistant(PIAssistantMessage(
                    content: [.text(PITextContent(text: "Resurrected on warm launch"))],
                    api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                    timestamp: warmDeletedAt + 5000,
                ))),
            )
            try DataAreaFiles.append(warmReply, to: warmJsonl)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3)], ofItemAtPath: warmJsonl.path)

            // Warm launch: first adopts cached index.sqlite (with warmId in deleted_markers), then beforeFirstScan cleanUp
            // removes warmMarker and reconciler re-indexes warmId -> ConversationFileList MUST replace remoteDeletedIds
            // instead of monotonically unioning so warmId reappears!
            let scanner2 = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            // After beforeFirstScan removes warmMarker, LocalDirectoryPackageScanner.scanDirectories reflects the clean state;
            // use a real LocalDirectoryPackageScanner so it reads disk right after beforeFirstScan runs!
            ConversationManager.makePackageScanner = { LocalDirectoryPackageScanner(area: $0) }
            _ = scanner2
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(warmId) != nil && !F.exists(warmMarker)
            }
            #expect(Self.listed(warmId)?.title == "Warm Launch Resurrection", "resurrected conversation reappears after warm launch")
            #expect(!F.exists(warmMarker), "deletion marker removed during warm-launch clean-up")
            let warmPreview = manager.recentConversations().first { $0.conversation.id == warmId }?.messagePreview
            #expect(warmPreview == "Resurrected on warm launch")
        }
    }

    // MARK: Group 3 — H3: Opening Not-Downloaded Placeholder Transitions Cleanly to Real UUID Session

    @Test @MainActor
    func `opening a not-downloaded placeholder hands off cleanly to real UUID session on arrival without dual-queue race`() async throws {
        try await Self.withAppArea("c41-h3-placeholder-open", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs = F.creationMs + 30_000
            let package = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: package)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let placeholderId = ConversationIndex.placeholderId(forPackagePath: relPath)

            // Direct FDConvStore.open on a placeholder id is refused (never opens a real store on the placeholder queue).
            #expect(throws: DataAreaError.self) {
                _ = try FDConvStore.open(
                    conversationId: placeholderId,
                    creation: Date(timeIntervalSince1970: TimeInterval(creationMs) / 1000),
                    root: root,
                    packageOverride: package,
                )
            }

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            // The list comes month by month. The app's own window may have made a conversation here after the last test, today's:
            // then that one is first and this one follows. An edit made in between would go another way.
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(placeholderId) != nil }
            #expect(manager.isConversationDownloading(placeholderId))

            // Edit the placeholder offline while it is still not downloaded.
            manager.editConversation(identifier: placeholderId) {
                $0.update(\.title, to: "Edited Offline Before Open")
                $0.update(\.isFavorite, to: true)
            }
            #expect(Self.listed(placeholderId)?.title == "Edited Offline Before Open", "the list shows the edit at once")
            #expect(Self.listed(placeholderId)?.isFavorite == true)
            try await DataAreaQueue.conversation(placeholderId).perform {}
            let pendingFile = PendingConversationEdits.fileURL(root: root)
            #expect(F.exists(pendingFile))

            // Open and select the placeholder conversation while still not downloaded.
            ChatSelection.shared.select(placeholderId)
            let placeholderSession = ConversationSessionManager.shared.session(for: placeholderId)
            await placeholderSession.waitUntilOpen()
            let placeholderEngine = try #require(placeholderSession.engine)
            #expect(placeholderEngine.isWaitingForDownload, "placeholder session waits cleanly without loading a real store")
            #expect(placeholderEngine.store.isClosed, "placeholder store remains a closed stand-in")

            // Package finishes downloading (NO scanner push yet — waitForDownload itself detects .downloaded and hands off to reconciler!).
            try ConversationIndexTests.writeConversation(
                id: realId,
                title: "Remote Title",
                isFavorite: false,
                autoRename: false,
                messages: [("u1", "user", "Hello from cloud"), ("a1", "assistant", "Synced reply body")],
                creationMs: creationMs,
                root: root,
            )
            try FileManager.default.removeItem(at: placeholder)

            // Also verify direct FDConvStore.open with placeholder id refuses even when downloaded.
            #expect(throws: FDConvStore.StoreError.sessionMismatch(existing: nil, expected: placeholderId)) {
                _ = try FDConvStore.open(
                    conversationId: placeholderId,
                    creation: Date(timeIntervalSince1970: TimeInterval(creationMs) / 1000),
                    root: root,
                    packageOverride: package,
                )
            }

            // Wait for waitForDownload -> reconciler.reconcilePackage -> applyIndexUpdate handoff to realId!
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                ChatSelection.shared.latestSelection.identifier == realId
                    && ConversationSessionManager.shared.cachedSession(for: placeholderId) == nil
                    && !F.exists(pendingFile)
            }

            let realSession = ConversationSessionManager.shared.session(for: realId)
            await realSession.waitUntilOpen()
            let realEngine = try #require(realSession.engine)
            #expect(realEngine.openError == nil && !realEngine.store.isClosed)
            #expect(realEngine.store.conversationId == realId)
            #expect(realEngine.store.info.title == "Edited Offline Before Open", "offline edit flushed on real UUID queue")
            #expect(realEngine.store.info.isFavorite == true)
            #expect(realSession.messages.contains { $0.document.contains("Synced reply body") })
            #expect(Self.listed(realId)?.title == "Edited Offline Before Open")
            #expect(Self.listed(placeholderId) == nil)

            // Part 2: Package already downloaded before FDConvSession.open runs on a placeholder id -> openOnQueue hands off immediately.
            let realId2 = F.newId()
            let creationMs2 = creationMs + 5000
            let pkg2 = ConversationPackage.packageURL(root: root, conversationId: realId2, creationMilliseconds: creationMs2)
            let placeholder2 = try F.placeholder(for: pkg2)
            let relPath2 = try #require(FDConvStore.relativePath(ofPackage: pkg2, root: root))
            let placeholderId2 = ConversationIndex.placeholderId(forPackagePath: relPath2)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { Self.listed(placeholderId2) != nil }

            // Download completes right BEFORE opening placeholderId2.
            try ConversationIndexTests.writeConversation(
                id: realId2,
                title: "Already Downloaded Before Open",
                autoRename: false,
                messages: [("u2", "user", "instant handoff")],
                creationMs: creationMs2,
                root: root,
            )
            try FileManager.default.removeItem(at: placeholder2)

            ChatSelection.shared.select(placeholderId2)
            _ = ConversationSessionManager.shared.session(for: placeholderId2)
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                ChatSelection.shared.latestSelection.identifier == realId2
                    && ConversationSessionManager.shared.cachedSession(for: placeholderId2) == nil
            }
            let realSession2 = ConversationSessionManager.shared.session(for: realId2)
            await realSession2.waitUntilOpen()
            #expect(realSession2.engine?.openError == nil && realSession2.engine?.store.conversationId == realId2)
            #expect(realSession2.engine?.store.info.title == "Already Downloaded Before Open")

            ConversationDataAreaSessionTests.close(realId)
            ConversationDataAreaSessionTests.close(realId2)
            try await DataAreaQueue.conversation(realId).perform {}
            try await DataAreaQueue.conversation(realId2).perform {}
        }
    }

    // MARK: An Edit of a Conversation That Is Not Downloaded

    @Test @MainActor
    func `what is changed while it cannot be stored stays in the list, is stored later, and is in the file once it arrives`() async throws {
        try await Self.withAppArea("edit-not-stored", iCloud: true) { sandbox, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs = F.creationMs + 90_000
            let package = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: package)
            let placeholderId = try ConversationIndex.placeholderId(forPackagePath: #require(FDConvStore.relativePath(ofPackage: package, root: root)))
            func scan() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL) }
            let scanner = ConversationIndexTests.FakeScanner(scan())
            ConversationManager.makePackageScanner = { _ in scanner }
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(placeholderId) != nil }

            /// Another conversation is listed: the list takes over what is stored of the edits.
            func listAnother(_ offset: Int64) async throws {
                let other = ConversationPackage.packageURL(root: root, conversationId: F.newId(), creationMilliseconds: creationMs + offset)
                try F.placeholder(for: other)
                let id = try ConversationIndex.placeholderId(forPackagePath: #require(FDConvStore.relativePath(ofPackage: other, root: root)))
                scanner.push(scan())
                try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(id) != nil }
            }

            let local = sandbox.directories.local
            let pendingFile = PendingConversationEdits.fileURL(root: root)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: local.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: local.path) }
            manager.editConversation(identifier: placeholderId) {
                $0.update(\.title, to: "Named on the train")
                $0.update(\.isFavorite, to: true)
            }
            try await DataAreaQueue.conversation(placeholderId).perform {}
            try #require(!F.exists(pendingFile))
            #expect(Self.listed(placeholderId)?.title == "Named on the train")
            try await listAnother(1000)
            #expect(Self.listed(placeholderId)?.title == "Named on the train")
            #expect(Self.listed(placeholderId)?.isFavorite == true)

            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: local.path)
            try await listAnother(2000)
            #expect(F.exists(pendingFile), "stored as soon as it can be, for the next start of the app")

            try ConversationIndexTests.writeConversation(
                id: realId, title: "Remote Title", autoRename: false, messages: [("u1", "user", "Hello")], creationMs: creationMs, root: root,
            )
            try FileManager.default.removeItem(at: placeholder)
            scanner.push(scan())
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(realId) != nil }
            #expect(Self.listed(realId)?.title == "Named on the train")
            let info = try ConversationInfo(contents: ConvArea.contents(package))
            #expect(info.title == "Named on the train" && info.isFavorite == true)
            #expect(!F.exists(pendingFile))
        }
    }

    /// `inFiles`: the person gave the package a name in Files, so its place does not say when it was made.
    @Test(arguments: [nil, "My trip notes"]) @MainActor
    func `what is changed in a conversation the list does not have at that moment is in its file once it arrives`(inFiles: String?) async throws {
        try await Self.withAppArea("edit-not-listed", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs = F.creationMs + 95_000
            let made = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let package = inFiles.map { ConversationPackageSafetyTests.renamed(made, $0) } ?? made
            let placeholderId = try ConversationIndex.placeholderId(forPackagePath: #require(FDConvStore.relativePath(ofPackage: package, root: root)))
            let scanner = ConversationIndexTests.FakeScanner()
            ConversationManager.makePackageScanner = { _ in scanner }
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try #require(Self.listed(placeholderId) == nil)

            manager.editConversation(identifier: placeholderId) {
                $0.update(\.title, to: "Named in a dialog")
                $0.update(\.shouldAutoRename, to: false)
            }
            try await DataAreaQueue.conversation(placeholderId).perform {}
            #expect(F.exists(PendingConversationEdits.fileURL(root: root)))
            #expect(Self.listed(placeholderId) == nil, "no row of a conversation that is not there")
            try ConversationIndexTests.writeConversation(
                id: realId, title: "Remote Title", messages: [("u1", "user", "Hello")], creationMs: creationMs, root: root,
            )
            if package != made { try FileManager.default.moveItem(at: made, to: package) }
            scanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Self.listed(realId) != nil }
            #expect(Self.listed(realId)?.title == "Named in a dialog")
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == "Named in a dialog")
        }
    }

    @Test @MainActor
    func `a title given to a conversation another device deleted meanwhile does not bring it back`() async throws {
        try await Self.withAppArea("edit-deleted-elsewhere", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs = F.creationMs + 97_000
            let package = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholderId = try ConversationIndex.placeholderId(forPackagePath: #require(FDConvStore.relativePath(ofPackage: package, root: root)))
            func scan() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL) }
            let scanner = ConversationIndexTests.FakeScanner()
            ConversationManager.makePackageScanner = { _ in scanner }
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            // The file and the deletion arrive while the dialog is open.
            try ConversationIndexTests.writeConversation(
                id: realId, title: "Remote Title", messages: [("u1", "user", "Hello")], creationMs: creationMs, root: root,
            )
            let marker = ConversationDeletion.markerURL(root: root, conversationId: realId)
            _ = try ConversationDeletion.writeMarker(at: marker, deletedAt: creationMs + 1_000_000)
            let jsonl = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            scanner.push(scan())
            let reconciler = try #require(manager.files.activeReconciler)
            await reconciler.waitUntilIdle()
            try #require(Self.listed(placeholderId) == nil && Self.listed(realId) == nil)

            manager.editConversation(identifier: placeholderId) { $0.update(\.title, to: "Named in a dialog") }
            await DataAreaQueue.drainAllQueues()
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == jsonl)
            scanner.push(scan())
            await reconciler.waitUntilIdle()
            #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: root)).isEmpty)
            // As at the next start.
            #expect(try await ConvTest.runOffMain { ConversationDeletion.cleanUp(root: root).cameBack }.isEmpty)
            #expect(!F.exists(package) && F.exists(marker))
        }
    }

    @Test
    func `changes the file cannot take are kept with later ones, never replace what it holds, and are forgotten when all is erased`() throws {
        try DataAreaSandbox.with("edits-not-stored") { sandbox in
            let file = try PendingConversationEdits.fileURL(root: ConvArea.area(sandbox).conversationsURL)
            let id = F.newId()
            func record(_ info: ConversationInfo) throws {
                try PendingConversationEdits.record(.init(conversationId: id, packagePath: "p", creationMs: F.creationMs, info: info), in: file)
            }
            func setReadable(_ isReadable: Bool) throws {
                try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o600 : 0], ofItemAtPath: file.path)
            }
            try record(ConversationInfo(title: "First", autoRename: false))
            let stored = try Data(contentsOf: file)

            try setReadable(false)
            #expect(throws: (any Error).self) { try record(ConversationInfo(title: "Second")) }
            #expect(throws: (any Error).self) { try record(ConversationInfo(isFavorite: true)) }
            #expect(PendingConversationEdits.all(in: file).map(\.title) == ["Second"])
            try setReadable(true)
            #expect(try Data(contentsOf: file) == stored)
            _ = PendingConversationEdits.all(in: file)
            // Only what the file holds from here on.
            PendingConversationEdits.forgetUnstored(in: file)
            let all = PendingConversationEdits.all(in: file)
            #expect(all.count == 1 && all.first?.info == ConversationInfo(title: "Second", isFavorite: true, autoRename: false))

            try setReadable(false)
            #expect(throws: (any Error).self) { try record(ConversationInfo(title: "Third")) }
            PendingConversationEdits.forgetUnstored(in: file)
            try setReadable(true)
            #expect(PendingConversationEdits.all(in: file) == all)
        }
    }

    // MARK: Group 4 — H4: Non-Blocking Main-Thread Lookups & Zero Off-Main UIKit Emoji Drawing

    @Test @MainActor
    func `known and conversation(for:) do not block when index.lock is held, and background lookupConversation never triggers UIKit emoji drawing`() async throws {
        try await Self.withAppArea("c41-h4-nonblocking-no-bg-uikit", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let id = F.newId()
            let creationMs = F.creationMs + 40_000
            try ConversationIndexTests.writeConversation(
                id: id,
                title: "Emoji Indexed Conversation",
                icon: .emoji("🦚"),
                isFavorite: true,
                // The app's own window may open it meanwhile, and gives a title that is not final a better one.
                autoRename: false,
                messages: [("u1", "user", "hello"), ("a1", "assistant", "world")],
                creationMs: creationMs,
                root: root,
            )
            let pendingId = F.newId()
            let pendingPkg = ConversationPackage.packageURL(root: root, conversationId: pendingId, creationMilliseconds: creationMs + 1000)
            _ = try F.placeholder(for: pendingPkg)
            let pendingRel = try #require(FDConvStore.relativePath(ofPackage: pendingPkg, root: root))
            let pendingPlaceholderId = ConversationIndex.placeholderId(forPackagePath: pendingRel)

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            let activeIndex = try #require(manager.files.activeIndex)

            // Part A: Hold `index.lock` on a background thread and verify main-thread `known` & `conversation(for:)`
            // return immediately (never waiting on SQLite lock) for both known and unknown ids.
            let lockAcquired = OSAllocatedUnfairLock(initialState: false)
            let lockReleased = OSAllocatedUnfairLock(initialState: false)
            let releaseLock = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                activeIndex.withLockForTesting {
                    lockAcquired.withLock { $0 = true }
                    releaseLock.wait()
                }
                lockReleased.withLock { $0 = true }
            }
            defer { releaseLock.signal() }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { lockAcquired.withLock { $0 } }

            let missingId = F.newId()
            let start = ContinuousClock.now
            let missingKnown = manager.files.known(missingId)
            let missingConv = manager.files.conversation(for: missingId)
            let foundKnown = manager.files.known(id)
            let foundConv = manager.files.conversation(for: id)
            let elapsed = ConversationFixtureTests.seconds(start)

            releaseLock.signal()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { lockReleased.withLock { $0 } }

            #expect(missingKnown == .unknown && missingConv == nil)
            #expect(foundKnown == .described && foundConv?.title == "Emoji Indexed Conversation")
            #expect(elapsed < 0.2, "main-thread known/conversation(for:) must never contend on index.lock (took \(elapsed)s)")

            // Part B: Record a pending offline edit with a brand-new emoji, clear ConversationIcon cache, and verify
            // background-thread `lookupConversation` + `ScriptConversationAPI.read` NEVER call UIKit emoji drawing!
            let pendingEdit = PendingConversationEdit(
                conversationId: nil,
                packagePath: pendingRel,
                creationMs: creationMs + 1000,
                info: ConversationInfo(title: "Pending With Uncached Emoji", icon: .emoji("🦜"), isFavorite: true),
            )
            try PendingConversationEdits.record(pendingEdit, in: PendingConversationEdits.fileURL(root: root))
            manager.files.refreshPendingEdits([pendingEdit])

            let originalHook = ConversationIcon.onDrawEmoji
            let draws = DataAreaNotes<(emoji: String, isMain: Bool)>()
            ConversationIcon.resetCache()
            ConversationIcon.onDrawEmoji = { emoji, isMain in
                draws.add((emoji, isMain))
            }
            defer { ConversationIcon.onDrawEmoji = originalHook }

            let bgResult: (title1: String?, title2: String?, scriptTitle: String?) = try await Task.detached {
                let c1 = ConversationManager.shared.lookupConversation(identifier: id)
                let c2 = ConversationManager.shared.lookupConversation(identifier: pendingPlaceholderId)
                let api = ScriptConversationAPI(currentID: nil)
                let script = try api.read([id])
                return (c1?.title, c2?.title, script["title"] as? String)
            }.value

            #expect(bgResult.title1 == "Emoji Indexed Conversation")
            #expect(bgResult.title2 == "Pending With Uncached Emoji")
            #expect(bgResult.scriptTitle == "Emoji Indexed Conversation")
            #expect(!draws.all.contains { !$0.isMain }, "background lookupConversation/ScriptConversationAPI must NEVER trigger UIKit emoji drawing (got \(draws.all))")
        }
    }

    // MARK: Group 5A — M1: Consecutive Async Writes (Write 1 Fails, Write 2 Succeeds) + Disk Reload Failure

    @Test @MainActor
    func `consecutive async writes where write 1 fails and write 2 succeeds preserve write 2, and unreadable disk reload does not fire onReloadedFromFile`() async throws {
        try await DataAreaSandbox.withAsync("c41-m1-async-write-reload") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            let creation = ConvArea.creation()
            let package = try ConversationIndexTests.writeConversation(
                id: id,
                title: "Initial Title",
                isFavorite: false,
                messages: [("u1", "user", "keep me")],
                creationMs: F.creationMs,
                root: root,
            )

            let originalRetryCount = FDConvStore.asyncWriteRetryCount
            let originalRetryDelay = FDConvStore.asyncWriteRetryDelay
            let originalHook = FDConvStore.beforeAsyncFileWrite
            FDConvStore.asyncWriteRetryCount = 1
            FDConvStore.asyncWriteRetryDelay = 0.01
            defer {
                FDConvStore.asyncWriteRetryCount = originalRetryCount
                FDConvStore.asyncWriteRetryDelay = originalRetryDelay
                FDConvStore.beforeAsyncFileWrite = originalHook
            }

            let store = try await DataAreaQueue.conversation(id).perform {
                try FDConvStore.open(conversationId: id, creation: creation, root: root)
            }

            // Part 1: Write 1 fails persistently (calls 1 & 2); Write 2 succeeds (call 3).
            // Tail reload MUST preserve Write 2 in memory and revert only Write 1!
            let hookCalls = OSAllocatedUnfairLock(initialState: 0)
            FDConvStore.beforeAsyncFileWrite = { convId, _ in
                guard convId == id else { return }
                let call = hookCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call <= 2 {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }

            let reloaded = OSAllocatedUnfairLock(initialState: false)
            let write2Succeeded = OSAllocatedUnfairLock(initialState: false)
            store.onReloadedFromFile = { reloaded.withLock { $0 = true } }
            store.onAsyncWriteSucceeded = { write2Succeeded.withLock { $0 = true } }

            // Enqueue Write 1 and Write 2 back-to-back on main while both are in flight.
            try store.describe(ConversationInfo(title: "Failed Write One"))
            try store.describe(ConversationInfo(isFavorite: true))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                reloaded.withLock { $0 } && write2Succeeded.withLock { $0 } && !store.hasAsyncWritesInFlight
            }
            try await DataAreaQueue.conversation(id).perform {}

            #expect(store.info.title == "Initial Title", "failed write 1 was rolled back from disk")
            #expect(store.info.isFavorite == true, "succeeded write 2 MUST NOT be erased by stale reload from write 1")
            let diskInfo = ConversationInfo(contents: try ConvArea.contents(package))
            #expect(diskInfo.title == "Initial Title" && diskInfo.isFavorite == true)

            // Part 1b: Failing `erase` followed immediately by a succeeding `describe` preserves the later write!
            let eraseHookCalls = OSAllocatedUnfairLock(initialState: 0)
            FDConvStore.beforeAsyncFileWrite = { convId, _ in
                guard convId == id else { return }
                let call = eraseHookCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call <= 2 {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
            let eraseReloaded = OSAllocatedUnfairLock(initialState: false)
            let postEraseSucceeded = OSAllocatedUnfairLock(initialState: false)
            store.onReloadedFromFile = { eraseReloaded.withLock { $0 = true } }
            store.onAsyncWriteSucceeded = { postEraseSucceeded.withLock { $0 = true } }

            try store.erase(["u1"])
            try store.describe(ConversationInfo(title: "Preserved After Failed Erase"))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                eraseReloaded.withLock { $0 } && postEraseSucceeded.withLock { $0 } && !store.hasAsyncWritesInFlight
            }
            try await DataAreaQueue.conversation(id).perform {}
            #expect(store.tree.entry(id: "u1")?.isErased == false, "failed erase was rolled back from disk")
            #expect(store.info.title == "Preserved After Failed Erase", "later write after failed erase survived tail reload")
            #expect(ConversationInfo(contents: try ConvArea.contents(package)).title == "Preserved After Failed Erase")

            // Part 2: Reload from disk itself fails (`diskContents == nil`) -> logs error, fires onReloadFailed,
            // and MUST NOT call onReloadedFromFile!
            let reloadSucceededCount = OSAllocatedUnfairLock(initialState: 0)
            let reloadFailed = OSAllocatedUnfairLock(initialState: false)
            store.onReloadedFromFile = { reloadSucceededCount.withLock { $0 += 1 } }
            store.onReloadFailed = { reloadFailed.withLock { $0 = true } }

            let jsonlURL = ConversationPackage.jsonlURL(package: package)
            FDConvStore.beforeAsyncFileWrite = { convId, attempt in
                guard convId == id else { return }
                if attempt == 2 {
                    // Remove jsonl right before reload runs so `DataAreaFiles.read(url)` fails.
                    try? FileManager.default.removeItem(at: jsonlURL)
                }
                throw CocoaError(.fileWriteVolumeReadOnly)
            }

            try store.describe(ConversationInfo(title: "Write With Unreadable Reload"))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { reloadFailed.withLock { $0 } }
            try await DataAreaQueue.conversation(id).perform {}
            #expect(reloadSucceededCount.withLock { $0 } == 0, "onReloadedFromFile must not fire when disk reload failed")
        }
    }

    // MARK: Group 5B — M2: `localInfoGeneration` Clears on Open Failure and `.notDownloaded` Handoff

    @Test @MainActor
    func `localInfoGeneration clears on open failure, root error, and notDownloaded handoff so later remote renames appear`() async throws {
        try await Self.withAppArea("c41-m2-local-info-gen", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let creationMs = F.creationMs + 50_000
            let manager = ConversationManager.shared

            // Case 1: `.unavailable` open failure while an edit is queued during `isOpening`.
            let idUnavail = F.newId()
            let pkgUnavail = try ConversationIndexTests.writeConversation(
                id: idUnavail,
                title: "Initial Remote",
                messages: [("u1", "user", "hi")],
                creationMs: creationMs,
                root: root,
            )
            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            #expect(Self.listed(idUnavail)?.title == "Initial Remote")

            // Corrupt the header so opening returns `.unavailable` (sessionMismatch), and slow coordination so we edit
            // while `isOpening == true`.
            let wrongHeader = try DataAreaFixtures.jsonl(id: F.newId(), entries: ["x1"], creationMs: creationMs)
            try wrongHeader.write(to: ConversationPackage.jsonlURL(package: pkgUnavail), options: .atomic)
            DataAreaFiles.coordinationDelay = 0.25

            let sessionUnavail = ConversationSessionManager.shared.session(for: idUnavail)
            #expect(sessionUnavail.engine?.isOpening == true)
            manager.editConversation(identifier: idUnavail) {
                $0.update(\.title, to: "Local Edit During Failed Open")
            }
            #expect(manager.files.currentLocalInfoGeneration(idUnavail) != nil)

            await sessionUnavail.waitUntilOpen()
            DataAreaFiles.coordinationDelay = nil
            #expect(sessionUnavail.engine?.openError != nil)
            try await DataAreaQueue.conversation(idUnavail).perform {}
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                manager.files.currentLocalInfoGeneration(idUnavail) == nil
            }

            // Now restore a valid package with a remote rename and verify `mergeReconciledLocked` does NOT mask it!
            try FileManager.default.removeItem(at: pkgUnavail)
            try ConversationIndexTests.writeConversation(
                id: idUnavail,
                title: "Remote Rename After Unavailable",
                messages: [("u1", "user", "hi")],
                creationMs: creationMs,
                root: root,
            )
            let unavailJsonl = ConversationPackage.jsonlURL(package: pkgUnavail)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3)], ofItemAtPath: unavailJsonl.path)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(idUnavail)?.title == "Remote Rename After Unavailable"
            }
            ConversationDataAreaSessionTests.close(idUnavail)

            // Case 2: `.notDownloaded` handoff into `PendingConversationEdits` during `isOpening`.
            let idEvicted = F.newId()
            let evictedMs = creationMs + 2000
            let pkgEvicted = try ConversationIndexTests.writeConversation(
                id: idEvicted,
                title: "Before Eviction",
                messages: [("u2", "user", "evicted")],
                creationMs: evictedMs,
                root: root,
            )
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { Self.listed(idEvicted)?.title == "Before Eviction" }

            // Evict package on disk right before opening (list still thinks it is downloaded so edit queues on opening engine).
            try FileManager.default.removeItem(at: pkgEvicted)
            let evictedPlaceholder = try F.placeholder(for: pkgEvicted)
            DataAreaFiles.coordinationDelay = 0.25

            let sessionEvicted = ConversationSessionManager.shared.session(for: idEvicted)
            #expect(sessionEvicted.engine?.isOpening == true)
            manager.editConversation(identifier: idEvicted) {
                $0.update(\.title, to: "Edited While Evicted Open")
            }
            #expect(manager.files.currentLocalInfoGeneration(idEvicted) != nil)

            await sessionEvicted.waitUntilOpen()
            DataAreaFiles.coordinationDelay = nil
            #expect(sessionEvicted.engine?.isWaitingForDownload == true)
            try await DataAreaQueue.conversation(idEvicted).perform {}
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                manager.files.currentLocalInfoGeneration(idEvicted) == nil
            }
            #expect(F.exists(PendingConversationEdits.fileURL(root: root)), "edit handed off to PendingConversationEdits")
            ConversationDataAreaSessionTests.close(idEvicted)
            try FileManager.default.removeItem(at: evictedPlaceholder)

            // Case 3: packageRoot failure during `isOpening` returns `.unavailable` and clears `localInfoGeneration`.
            let convFallback = manager.createNewConversation { $0.update(\.title, to: "Fallback Target") }
            let fallbackId = convFallback.id
            ConversationDataAreaSessionTests.close(fallbackId)
            try await DataAreaQueue.conversation(fallbackId).perform {}
            let fallbackPkg = FDConvStore.packageURL(conversationId: fallbackId, creation: convFallback.creation, root: root)
            try? FileManager.default.removeItem(at: fallbackPkg)

            // Temporarily fail packageRoot resolution inside openOnQueue (after slight delay) so open fails as unavailable.
            let savedRootSource = FDConvSession.packageRootSource
            FDConvSession.packageRootSource = .init(
                resolve: {
                    Thread.sleep(forTimeInterval: 0.15)
                    throw CocoaError(.fileNoSuchFile)
                },
                state: { .ready(root) },
            )
            let sessionFallback = ConversationSessionManager.shared.session(for: fallbackId)
            #expect(sessionFallback.engine?.isOpening == true)
            manager.editConversation(identifier: fallbackId) {
                $0.update(\.title, to: "Edited During Root Failure")
            }
            #expect(manager.files.currentLocalInfoGeneration(fallbackId) != nil)
            await sessionFallback.waitUntilOpen()
            FDConvSession.packageRootSource = savedRootSource
            #expect(sessionFallback.engine?.openError != nil, "open failed as unavailable")
            #expect(manager.files.currentLocalInfoGeneration(fallbackId) == nil, "localInfoGeneration cleared on root failure")
            ConversationSessionManager.shared.invalidateSession(for: fallbackId)
        }
    }

    // MARK: Group 5C — M3: Offline Pending Edit + Remote Deletion Marker Discards Edit Without Resurrecting

    @Test
    func `offline pending edit meeting a remote deletion marker discards the edit and does not resurrect the conversation`() throws {
        try DataAreaSandbox.with("c41-m3-pending-edit-deleted") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            let id = F.newId()
            let creationMs = F.creationMs + 60_000
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let pendingFile = PendingConversationEdits.fileURL(root: root)

            // Device A recorded an offline rename while package was not downloaded; Device B deleted the conversation.
            let deletedAt = creationMs + 10_000
            let edit = PendingConversationEdit(
                conversationId: id,
                packagePath: relPath,
                creationMs: creationMs,
                info: ConversationInfo(title: "Must Not Resurrect", isFavorite: true),
                updatedAtMs: deletedAt - 1000,
            )
            try PendingConversationEdits.record(edit, in: pendingFile)
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: root, conversationId: id),
                deletedAt: deletedAt,
            )

            // Package finishes downloading (records older than deletedAt).
            try ConversationIndexTests.writeConversation(
                id: id,
                title: "Original Before Delete",
                messages: [("u1", "user", "old content")],
                creationMs: creationMs,
                root: root,
            )
            let jsonlBefore = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))

            // 1. PendingConversationEdits.flushIfDownloaded MUST discard the local edit and write NOTHING!
            let flushed = try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: relPath, root: root)
            #expect(!flushed)
            #expect(!F.exists(pendingFile), "local pending edit discarded")
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == jsonlBefore, "no lines appended to deleted package")

            // 2. FDConvStore.openOnQueue with a pending edit (even if updatedAtMs > deletedAt, deletion wins!) MUST also
            //    discard the edit and write NOTHING!
            let editLater = PendingConversationEdit(
                conversationId: id,
                packagePath: relPath,
                creationMs: creationMs,
                info: ConversationInfo(title: "Later Clock Skew Edit"),
                updatedAtMs: deletedAt + 5000,
            )
            try PendingConversationEdits.record(editLater, in: pendingFile)
            let store = try FDConvStore.open(
                conversationId: id,
                creation: Date(timeIntervalSince1970: TimeInterval(creationMs) / 1000),
                root: root,
                packageOverride: package,
            )
            store.close()
            #expect(!F.exists(pendingFile), "openOnQueue discarded pending edit for deleted conversation")
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == jsonlBefore, "openOnQueue appended nothing")

            // 3. Reconciler and cleanUp confirm the deleted conversation stays deleted and does NOT resurrect.
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)
            let stats = reconciler.reconcileNow(progressive: true)
            let indexedDeleted = try index.entry(id: id)
            #expect(stats.skippedMarkedCount == 1 && indexedDeleted == nil)
            let cleaned = ConversationDeletion.cleanUp(root: root)
            #expect(cleaned.cameBack.isEmpty && cleaned.removed.map(\.lastPathComponent) == [package.lastPathComponent])
            #expect(!F.exists(package))
            reconciler.stopAndWait()
            index.close()
        }
    }

    // MARK: Group 5D — M4 & L1: Late-Arriving Custom Attachment Icon + Scanner/Reconciler `deinit` Stop

    @Test
    func `late-arriving custom attachment icon is picked up on next incremental reconcile and scanner/reconciler deinit stops cleanly`() throws {
        try DataAreaSandbox.with("c41-m4-l1-late-icon-deinit") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            let id = F.newId()
            let creationMs = F.creationMs + 70_000
            let picture = FDConvGeneratedImageTests.png(3)
            let pictureName = ConversationAttachmentFile.fileName(for: picture, type: ConversationAttachmentFile.detectType(picture))

            // Write conversation referencing `.attachment(pictureName)` WITHOUT writing the attachment bytes yet
            // (instead put an `.icloud` placeholder for the attachment, simulating jsonl arriving before attachment).
            let package = try ConversationIndexTests.writeConversation(
                id: id,
                title: "Custom Icon Conversation",
                icon: .attachment(pictureName),
                iconPicture: nil,
                messages: [("u1", "user", "hello")],
                creationMs: creationMs,
                root: root,
            )
            let attachmentURL = ConversationPackage.attachmentURL(package: package, fileName: pictureName)
            let attachmentPlaceholder = try F.placeholder(for: attachmentURL)

            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)

            // Full build: icon is `.attachment`, `iconData` is nil, download of attachment was requested.
            let firstStats = reconciler.reconcileNow(progressive: true)
            #expect(firstStats.parsedCount == 1)
            let beforeEntry = try #require(try index.entry(id: id))
            #expect(beforeEntry.icon == .attachment(pictureName) && beforeEntry.iconData == nil)
            #expect(downloads.all.contains(pictureName), "missing attachment icon download requested")

            // Incremental reconcile while attachment is still missing: no change emitted.
            let stillMissingStats = reconciler.reconcileNow(progressive: false)
            #expect(!stillMissingStats.changed)
            #expect(try index.entry(id: id)?.iconData == nil)

            // Attachment icon arrives WITHOUT modifying conversation.jsonl (same size and mtime!).
            let statBefore = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: package))
            try picture.write(to: attachmentURL, options: .atomic)
            try FileManager.default.removeItem(at: attachmentPlaceholder)
            let statAfter = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: package))
            #expect(statBefore.size == statAfter.size && statBefore.mtimeMs == statAfter.mtimeMs)

            // Next incremental reconcile MUST NOT skip this package — picks up the newly arrived icon bytes!
            let arrivedStats = reconciler.reconcileNow(progressive: false)
            #expect(arrivedStats.changed && arrivedStats.parsedCount == 1)
            let afterEntry = try #require(try index.entry(id: id))
            #expect(afterEntry.icon == .attachment(pictureName) && afterEntry.iconData == picture)

            // Subsequent incremental reconcile now hits the fast skip path (0 parsed, 1 skipped).
            let noopStats = reconciler.reconcileNow(progressive: false)
            #expect(!noopStats.changed && noopStats.parsedCount == 0 && noopStats.skippedUnchangedCount == 1)

            reconciler.stopAndWait()

            // L1 smoke check: LocalDirectoryPackageScanner, UbiquitousMetadataPackageScanner, and
            // ConversationIndexReconciler stop cleanly in `deinit` without explicit `stop()`.
            do {
                let tempLocalScanner = LocalDirectoryPackageScanner(area: area)
                tempLocalScanner.start(onUpdate: { _ in }, onDelta: { _ in })
                let tempUbiquitousScanner = UbiquitousMetadataPackageScanner(area: area)
                _ = tempUbiquitousScanner.makeMetadataQuery()
                let tempReconciler = ConversationIndexReconciler(area: area, index: index, scanner: ConversationIndexTests.FakeScanner())
                tempReconciler.start(initialFullBuild: false)
            }
            DataAreaFilePresenterRegistry.waitForPendingOperations()
            index.close()
        }
    }

    // MARK: Group 6 — CI Main-Thread Addendum: File Presenters & Active Reconciler Never Block Main

    @Test @MainActor
    func `file presenter add and remove run off main and delete with active watcher and reconciler never stalls main under slow coordination`() async throws {
        try await Self.withAppArea("c41-nonblocking-presenters") { _, _, _ in
            let registrations = DataAreaNotes<(isAdd: Bool, isMain: Bool)>()
            let originalHook = DataAreaFilePresenterRegistry.onRegistration
            let originalGuide = ConversationManager.shouldShowGuideMessage
            DataAreaFilePresenterRegistry.onRegistration = { isAdd, isMain in
                registrations.add((isAdd, isMain))
            }
            ConversationManager.shouldShowGuideMessage = false
            defer {
                DataAreaFilePresenterRegistry.onRegistration = originalHook
                ConversationManager.shouldShowGuideMessage = originalGuide
            }

            let manager = ConversationManager.shared
            DataAreaQueue.forbidsMainThreadWaits = true
            DataAreaFiles.coordinationDelay = 0.35

            // Start the real LocalDirectoryPackageScanner + reconciler so directory presenters are live too.
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()

            let createStart = DispatchTime.now().uptimeNanoseconds
            let created = manager.createNewConversation {
                $0.update(\.title, to: "Nonblocking Presenter Chat")
                $0.update(\.shouldAutoRename, to: false)
            }
            let createElapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - createStart) / 1_000_000_000
            let id = created.id
            defer {
                ConversationDataAreaSessionTests.close(id)
            }
            #expect(createElapsed < 0.30, "createNewConversation waited \(createElapsed)s on main")

            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            let package = engine.store.packageURL
            let jsonl = ConversationPackage.jsonlURL(package: package)

            // Wait for async presenter registration, then verify the watcher still sees a foreign write.
            await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
            let nowMs = ConversationTimestamp.milliseconds(of: Date())
            let foreignTitle = ConversationEntry(
                id: FDConvStore.newId(),
                parentId: engine.store.activeLeafId,
                timestamp: ConversationTimestamp.string(milliseconds: nowMs),
                body: .sessionInfo(name: "Foreign Watcher Update"),
            )
            try await ConvTest.runOffMain {
                try DataAreaFiles.append(foreignTitle, to: jsonl)
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                engine.store.tree.entry(id: foreignTitle.id) != nil && Self.listed(id)?.title == "Foreign Watcher Update"
            }

            // Kick off slow coordinated reads in the background right before deleting on main so filecoordinationd
            // is actively holding the package while deleteConversation -> watcher.stop() runs on the main thread.
            let hammerStarted = OSAllocatedUnfairLock(initialState: false)
            let hammer = Task.detached {
                hammerStarted.withLock { $0 = true }
                for _ in 0 ..< 3 {
                    _ = try? DataAreaFiles.readIfPresent(jsonl)
                }
            }
            try await ConvTest.waitUntil(timeout: .seconds(5)) { hammerStarted.withLock { $0 } }
            try await Task.sleep(for: .milliseconds(40))

            let deleteStart = DispatchTime.now().uptimeNanoseconds
            manager.deleteConversation(identifier: id)
            let deleteElapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - deleteStart) / 1_000_000_000
            #expect(deleteElapsed < 0.30, "deleteConversation waited \(deleteElapsed)s on main while coordination was active")
            #expect(Self.listed(id) == nil)

            await hammer.value
            try await DataAreaQueue.conversation(id).perform {}
            await manager.files.resetAndStopReconciler()
            await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()

            let recorded = registrations.all
            #expect(recorded.contains { $0.isAdd }, "file presenters were registered")
            #expect(recorded.contains { !$0.isAdd }, "file presenters were unregistered")
            #expect(!recorded.contains { $0.isMain }, "no NSFileCoordinator presenter registration/unregistration ever ran on main")
        }
    }

    // MARK: Group 7 — Ato 5778 Edge Cases (Offline Placeholder Delete + Later Reply; Remotely Deleted Placeholder Poll)

    @Test @MainActor
    func `offline deleted placeholder resurrects when downloaded package holds a reply newer than deletedAt`() async throws {
        try await Self.withAppArea("c41-placeholder-resurrect", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs: Int64 = 1_765_400_000_000
            let pkg = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: pkg)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: pkg, root: root))
            let placeholderId = ConversationIndex.placeholderId(forPackagePath: relPath)

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            #expect(Self.listed(placeholderId) != nil)

            // Delete the placeholder offline at t1: immediately hidden and recorded in Local/pending-deletions.json.
            let deleteTimeMs = ConversationTimestamp.milliseconds(of: Date())
            manager.deleteConversation(identifier: placeholderId)
            #expect(Self.listed(placeholderId) == nil, "placeholder hidden immediately on offline delete")
            let pendingListURL = FDConvStore.pendingDeletionsURL(root: root)
            let pendingBefore = FDConvStore.pendingDeletions(in: pendingListURL)
            #expect(pendingBefore.contains { $0.isPlaceholder && $0.package == relPath })

            // Another device replied at t2 > t1 before this device's delete arrived; the downloaded package now arrives.
            let replyMs = deleteTimeMs + 60_000
            var bytes = try ConversationFileWriter.newFile(
                header: PISessionHeader(id: realId, timestamp: ConversationTimestamp.string(milliseconds: creationMs)),
            )
            bytes = try ConversationFileWriter.appending(
                ConversationEntry(id: "t1", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: creationMs + 10), body: .sessionInfo(name: "Resurrected Placeholder")),
                to: bytes,
            )
            bytes = try ConversationFileWriter.appending(
                ConversationEntry(
                    id: "u-later",
                    parentId: "t1",
                    timestamp: ConversationTimestamp.string(milliseconds: replyMs),
                    body: .message(.user(PIUserMessage(content: .text("replied on another device"), timestamp: replyMs))),
                ),
                to: bytes,
            )
            try ConversationPackage.write(jsonl: bytes, attachments: [:], to: pkg)
            try FileManager.default.removeItem(at: placeholder)

            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                Self.listed(realId)?.title == "Resurrected Placeholder"
            }
            #expect(F.exists(pkg), "package with newer reply must NOT be deleted")
            #expect(!F.exists(ConversationDeletion.markerURL(root: root, conversationId: realId)), "no deletion marker written when newer reply won")
            #expect(!FDConvStore.pendingDeletions(in: pendingListURL).contains { $0.package == relPath }, "local pending deletion cleared")
        }
    }

    @Test @MainActor
    func `opening a placeholder that gets remotely deleted or vanishes stops polling and closes session cleanly`() async throws {
        try await Self.withAppArea("c41-placeholder-remote-delete-stop", iCloud: true) { _, area, _ in
            let root = area.conversationsURL
            let realId = F.newId()
            let creationMs: Int64 = 1_765_450_000_000
            let pkg = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: creationMs)
            let placeholder = try F.placeholder(for: pkg)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: pkg, root: root))
            let placeholderId = ConversationIndex.placeholderId(forPackagePath: relPath)

            let fakeScanner = ConversationIndexTests.FakeScanner(
                LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL),
            )
            ConversationManager.makePackageScanner = { _ in fakeScanner }

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            #expect(Self.listed(placeholderId) != nil)

            // Open the not-downloaded placeholder so waitForDownload starts polling.
            let session = ConversationSessionManager.shared.session(for: placeholderId)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            #expect(engine.isWaitingForDownload)

            // Remote device deleted the conversation: marker arrives and package downloads (or vanishes).
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: root, conversationId: realId),
                deletedAt: creationMs + 100_000,
            )
            try ConversationIndexTests.writeConversation(
                id: realId, title: "Remotely Deleted", icon: nil,
                messages: [("u1", "user", "old message before delete")],
                creationMs: creationMs, root: root,
            )
            try FileManager.default.removeItem(at: placeholder)

            // Next waitForDownload tick calls handoffDownloadedPlaceholder -> reconciler returns .deleted -> closes cleanly!
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                engine.isDeleted && ConversationSessionManager.shared.cachedSession(for: placeholderId) == nil
            }
            #expect(Self.listed(placeholderId) == nil && Self.listed(realId) == nil)
        }
    }
}
