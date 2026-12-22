@preconcurrency @testable import FlowDown
import Foundation
import os
import SQLite3
@testable import Storage
import Testing

/// Step 3, commit 4: storage-level tests for `ConversationIndex` (`index.sqlite`), `ConversationIndexReconciler`,
/// `DataAreaPackageScanner` (`LocalDirectoryPackageScanner` & `UbiquitousMetadataPackageScanner`), pending edits for
/// not-downloaded packages (`PendingConversationEdits`), open-conversation async write retry/reload, root-id isolation,
/// and large-library timings. Every test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct ConversationIndexTests {
    typealias F = DataAreaFixtures

    /// Push-driven fake scanner conforming to `DataAreaPackageScanner` so tests drive the exact reconciler path
    /// that `NSMetadataQuery` uses without real iCloud.
    final class FakeScanner: DataAreaPackageScanner, @unchecked Sendable {
        private let lock = NSLock()
        private var current: DataAreaDiscovery
        private var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
        private var onDelta: (@Sendable (DataAreaDelta) -> Void)?
        private var stopped = false

        init(_ initial: DataAreaDiscovery = DataAreaDiscovery()) {
            current = initial
        }

        func scan() -> DataAreaDiscovery { lock.withLock { current } }

        func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void) {
            let discovery = lock.withLock { () -> DataAreaDiscovery? in
                guard !stopped else { return nil }
                self.onUpdate = onUpdate
                self.onDelta = onDelta
                return current
            }
            if let discovery { onUpdate(discovery) }
        }

        func triggerScan() {
            let (cb, discovery) = lock.withLock { (stopped ? nil : onUpdate, current) }
            cb?(discovery)
        }

        /// One update of the listing; `scan()` keeps answering with the last whole one.
        func push(_ delta: DataAreaDelta) {
            lock.withLock { stopped ? nil : onDelta }?(delta)
        }

        func push(_ discovery: DataAreaDiscovery) {
            let cb = lock.withLock { () -> (@Sendable (DataAreaDiscovery) -> Void)? in
                current = discovery
                return stopped ? nil : onUpdate
            }
            cb?(discovery)
        }

        func stop() {
            lock.withLock {
                stopped = true
                onUpdate = nil
            }
        }
    }

    /// Writes a `.fdconv` package with title, optional icon/favorite, and user/assistant messages.
    @discardableResult
    static func writeConversation(
        id: String,
        title: String? = nil,
        icon: ConversationInfo.Icon? = nil,
        iconPicture: Data? = nil,
        isFavorite: Bool? = nil,
        autoRename: Bool? = nil,
        messages: [(id: String, role: String, text: String)],
        creationMs: Int64,
        root: URL,
    ) throws -> URL {
        var file = try ConversationFileWriter.newFile(
            header: PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs)),
        )
        var parentId: String?
        var tick: Int64 = 1
        for msg in messages {
            let ts = creationMs + tick
            tick += 1
            let entry: ConversationEntry
            if msg.role == "user" {
                entry = ConvArea.user(msg.id, parent: parentId, ms: ts, text: msg.text)
            } else {
                entry = ConversationEntry(
                    id: msg.id,
                    parentId: parentId,
                    timestamp: ConversationTimestamp.string(milliseconds: ts),
                    body: .message(.assistant(PIAssistantMessage(
                        content: [.text(PITextContent(text: msg.text))],
                        api: "openai-completions",
                        provider: "test",
                        model: "gpt-4.1",
                        stopReason: "stop",
                        timestamp: ts,
                    ))),
                )
            }
            file = try ConversationFileWriter.appending(entry, to: file)
            parentId = msg.id
        }
        let info = ConversationInfo(title: title, icon: icon, isFavorite: isFavorite, autoRename: autoRename)
        for record in info.records(parentId: parentId) {
            let ts = creationMs + tick
            tick += 1
            let entry = ConversationEntry(
                id: record.id,
                parentId: record.parentId,
                timestamp: ConversationTimestamp.string(milliseconds: ts),
                body: record.body,
            )
            file = try ConversationFileWriter.appending(entry, to: file)
        }
        var attachments: [String: Data] = [:]
        if case let .attachment(name)? = icon, let iconPicture {
            attachments[name] = iconPicture
        }
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        try ConversationPackage.write(jsonl: file, attachments: attachments, to: package)
        return package
    }

    // MARK: 1. Full Rebuild == Incremental, Delete & Rebuild, Version Bump, Corruption

    @Test
    func `full rebuild equals incremental, delete and rebuild matches, version bump and corrupt file rebuild without touching data area`() throws {
        try DataAreaSandbox.with("index-integrity") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let indexURL = ConversationIndex.defaultFileURL(for: area)

            // Three months so we also assert newest-month-first ordering on full rebuild.
            let novMs: Int64 = 1_762_300_800_000 // 2025-11-05
            let decMs: Int64 = 1_764_892_800_000 // 2025-12-05
            let janMs: Int64 = 1_767_571_200_000 // 2026-01-05

            let idNov = F.newId()
            let idDec = F.newId()
            let idJan = F.newId()
            let idMarked = F.newId()
            let picture = FDConvGeneratedImageTests.png(1)
            let pictureName = ConversationAttachmentFile.fileName(for: picture, type: ConversationAttachmentFile.detectType(picture))

            try Self.writeConversation(
                id: idNov, title: "November Notes", icon: .emoji("🍁"), isFavorite: false,
                messages: [("u1", "user", "Discuss autumn foliage"), ("a1", "assistant", "Maples turn crimson in November.")],
                creationMs: novMs, root: root,
            )
            try Self.writeConversation(
                id: idDec, title: "December Plan", icon: .attachment(pictureName), iconPicture: picture, isFavorite: true,
                messages: [("u2", "user", "Winter trip checklist"), ("a2", "assistant", "Pack gloves and thermals.")],
                creationMs: decMs, root: root,
            )
            try Self.writeConversation(
                id: idMarked, title: "Should Never Index",
                messages: [("u4", "user", "secret deleted text")],
                creationMs: decMs + 5000, root: root,
            )
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: root, conversationId: idMarked), deletedAt: .max)

            // Build incrementally: start with Nov + Dec + marked, then add Jan, then edit Nov.
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            #expect(index.needsFullRebuild)
            #expect(try F.isExcludedFromBackup(indexURL.deletingLastPathComponent()), "Index/<root id>/ excluded from backup")
            #expect(try F.isExcludedFromBackup(indexURL), "index.sqlite excluded from backup")

            let reconciler = ConversationIndexReconciler(area: area, index: index)
            let firstStats = reconciler.reconcileNow(progressive: true)
            #expect(firstStats.monthOrder == ["2025-12", "2025-11"], "newest month first on full build")
            #expect(firstStats.parsedCount == 2)
            #expect(firstStats.skippedMarkedCount == 1)
            #expect(!index.needsFullRebuild)
            #expect(try index.entry(id: idMarked) == nil, "marked package never indexed")

            // Add Jan conversation and modify Nov conversation incrementally.
            try Self.writeConversation(
                id: idJan, title: "January Kickoff", icon: .emoji("🎯"), isFavorite: false,
                messages: [("u3", "user", "New year goals"), ("a3", "assistant", "Ship FlowDown 6.0 cleanly.")],
                creationMs: janMs, root: root,
            )
            let novPackage = ConversationPackage.packageURL(root: root, conversationId: idNov, creationMilliseconds: novMs)
            let novJsonl = ConversationPackage.jsonlURL(package: novPackage)
            let renameEntry = ConversationEntry(
                id: F.newId(), parentId: "a1",
                timestamp: ConversationTimestamp.string(milliseconds: novMs + 10_000),
                body: .sessionInfo(name: "November Updated"),
            )
            try DataAreaFiles.append(renameEntry, to: novJsonl)
            // Bump mtime explicitly by 2 seconds so filesystem second-resolution timestamps always advance.
            let future = Date().addingTimeInterval(2)
            try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: novJsonl.path)

            let incStats = reconciler.reconcileNow(progressive: false)
            #expect(incStats.parsedCount == 2, "only new Jan and changed Nov reparsed")
            #expect(incStats.skippedUnchangedCount == 1, "unchanged Dec skipped")

            // Incremental no-op parses zero packages.
            let noopStats = reconciler.reconcileNow(progressive: false)
            #expect(noopStats.parsedCount == 0 && noopStats.skippedUnchangedCount == 3)

            let incrementalEntries = try index.allEntries()
            let incrementalFTSCount = try index.fullTextTotalRowCount()
            #expect(incrementalEntries.map(\.id) == [idJan, idDec, idNov])
            #expect(incrementalEntries[0].lastMessagePreview == "Ship FlowDown 6.0 cleanly.")
            #expect(incrementalEntries[0].rowCount == 2 && incrementalEntries[0].hasChatMessages)
            #expect(incrementalEntries[1].iconData == picture)
            #expect(incrementalEntries[2].title == "November Updated")
            #expect(try index.searchFullText("crimson").map(\.conversationId) == [idNov])
            #expect(try index.searchFullText("thermals").map(\.conversationId) == [idDec])
            #expect(try index.searchFullText("FlowDown").map(\.conversationId) == [idJan])
            #expect(try index.searchFullText("secret").isEmpty, "marked package text never in FTS")

            // Delete the index and rebuild from scratch -> identical rows and FTS count.
            reconciler.stopAndWait()
            index.close()
            try FileManager.default.removeItem(at: indexURL)
            let rebuiltIndex = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            #expect(rebuiltIndex.needsFullRebuild)
            let rebuiltReconciler = ConversationIndexReconciler(area: area, index: rebuiltIndex)
            let fullStats = rebuiltReconciler.reconcileNow(progressive: true)
            #expect(fullStats.monthOrder == ["2026-01", "2025-12", "2025-11"])
            #expect(try rebuiltIndex.allEntries() == incrementalEntries, "full rebuild equals incremental result")
            #expect(try rebuiltIndex.fullTextTotalRowCount() == incrementalFTSCount)

            // Version bump -> index deleted and rebuilt.
            rebuiltReconciler.stopAndWait()
            rebuiltIndex.close()
            let bumpedIndex = try ConversationIndex(
                fileURL: indexURL,
                rootIdentity: area.identity,
                schemaVersion: ConversationIndex.currentSchemaVersion + 1,
            )
            #expect(bumpedIndex.needsFullRebuild && bumpedIndex.rebuildCount == 1, "version bump triggers delete and rebuild")
            let bumpedReconciler = ConversationIndexReconciler(area: area, index: bumpedIndex)
            _ = bumpedReconciler.reconcileNow(progressive: true)
            #expect(try bumpedIndex.allEntries() == incrementalEntries)
            bumpedReconciler.stopAndWait()
            bumpedIndex.close()

            // Corrupt index file -> deleted and rebuilt, nothing in the data area touched.
            let dataAreaBefore = DataAreaSandbox.snapshot(of: area.rootURL)
            try Data("definitely-not-a-valid-sqlite-database-file".utf8).write(to: indexURL, options: .atomic)
            let recoveredIndex = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            #expect(recoveredIndex.needsFullRebuild && recoveredIndex.rebuildCount == 1, "corrupt index wiped and recreated")
            let recoveredReconciler = ConversationIndexReconciler(area: area, index: recoveredIndex)
            _ = recoveredReconciler.reconcileNow(progressive: true)
            #expect(try recoveredIndex.allEntries() == incrementalEntries)
            #expect(DataAreaSandbox.snapshot(of: area.rootURL) == dataAreaBefore, "corrupt index rebuild never touches data area")
            recoveredReconciler.stopAndWait()
            recoveredIndex.close()
        }
    }

    // MARK: 2. Live Updates Without Relaunch + Marked Packages Never Indexed

    @Test
    func `foreign package appears, changes, vanishes or gets marked without relaunch, and metadata query scanner parses ubiquitous items`() async throws {
        try await DataAreaSandbox.withAsync("index-live") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            let fakeScanner = FakeScanner()
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: fakeScanner)
            let updates = DataAreaNotes<[ConversationIndexEntry]>()

            reconciler.start(
                initialFullBuild: true,
                onInitialBatch: { entries, _ in updates.add(entries) },
                onChange: { _ in updates.add((try? index.allEntries()) ?? []) },
            )
            defer {
                reconciler.stopAndWait()
                index.close()
            }

            try await ConvTest.waitUntil(timeout: .seconds(15)) { !updates.all.isEmpty }
            #expect(updates.all.last?.isEmpty == true)

            // 1. Foreign package appears (another device) -> row added without relaunch.
            let foreignId = F.newId()
            let foreignMs = F.creationMs + 20_000
            let foreignPkg = try Self.writeConversation(
                id: foreignId, title: "From Another Mac",
                messages: [("u1", "user", "Hello from Mac"), ("a1", "assistant", "Synced via iCloud")],
                creationMs: foreignMs, root: root,
            )
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { updates.all.last?.map(\.id) == [foreignId] }
            #expect(updates.all.last?.first?.title == "From Another Mac")
            #expect(updates.all.last?.first?.lastMessagePreview == "Synced via iCloud")

            // 2. Changed jsonl -> row and FTS updated without relaunch.
            let jsonl = ConversationPackage.jsonlURL(package: foreignPkg)
            let reply2 = ConversationEntry(
                id: F.newId(), parentId: "a1",
                timestamp: ConversationTimestamp.string(milliseconds: foreignMs + 5000),
                body: .message(.assistant(PIAssistantMessage(
                    content: [.text(PITextContent(text: "Updated reply with xylophone keyword"))],
                    api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                    timestamp: foreignMs + 5000,
                ))),
            )
            try DataAreaFiles.append(reply2, to: jsonl)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3)], ofItemAtPath: jsonl.path)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                updates.all.last?.first?.lastMessagePreview == "Updated reply with xylophone keyword"
            }
            #expect(try index.searchFullText("xylophone").map(\.conversationId) == [foreignId])

            // 3. Deletion marker written -> row and FTS gone without relaunch.
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: root, conversationId: foreignId), deletedAt: .max)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { updates.all.last?.isEmpty == true }
            #expect(try index.fullTextRowCount(conversationId: foreignId) == 0)

            // 4. Another foreign package appears then vanishes -> row gone without relaunch.
            let tempId = F.newId()
            let tempPkg = try Self.writeConversation(
                id: tempId, title: "Ephemeral", messages: [("u1", "user", "temporary")],
                creationMs: foreignMs + 10_000, root: root,
            )
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { updates.all.last?.map(\.id) == [tempId] }
            try DataAreaFiles.remove(tempPkg)
            fakeScanner.push(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { updates.all.last?.isEmpty == true }

            // 5. Verify UbiquitousMetadataPackageScanner query configuration and item parsing.
            let iCloudArea = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let mdScanner = UbiquitousMetadataPackageScanner(area: iCloudArea)
            let query = mdScanner.makeMetadataQuery()
            #expect(query.searchScopes as? [String] == [NSMetadataQueryUbiquitousDataScope])
            #expect(query.operationQueue === mdScanner.operationQueue)
            #expect(mdScanner.operationQueue !== OperationQueue.main)

            let dlPkg = try Self.writeConversation(
                id: F.newId(), title: "In iCloud", messages: [("u1", "user", "hi")],
                creationMs: foreignMs + 30_000, root: iCloudArea.conversationsURL,
            )
            let placeholderPkg = ConversationPackage.packageURL(
                root: iCloudArea.conversationsURL, conversationId: F.newId(), creationMilliseconds: foreignMs + 40_000,
            )
            let downloadedMarkerURL = ConversationDeletion.markerURL(
                root: iCloudArea.conversationsURL,
                conversationId: "deadbeef-0000-4000-8000-000000000001",
            )
            let undownloadedMarkerURL = ConversationDeletion.markerURL(
                root: iCloudArea.conversationsURL,
                conversationId: "deadbeef-0000-4000-8000-000000000002",
            )
            let parsed = UbiquitousMetadataPackageScanner.discovery(
                from: [
                    .init(url: dlPkg, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
                    .init(url: placeholderPkg, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded),
                    .init(url: downloadedMarkerURL, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
                    .init(url: undownloadedMarkerURL, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded),
                ],
                conversationsURL: iCloudArea.conversationsURL,
                deletedURL: iCloudArea.deletedURL,
            )
            #expect(parsed.deletedIds == ["deadbeef-0000-4000-8000-000000000001"])
            #expect(parsed.undownloadedDeletedIds == ["deadbeef-0000-4000-8000-000000000002"])
            #expect(parsed.packages.count == 2)
            #expect(parsed.packages.first?.isDownloaded == false, "newest package is placeholder and listed first")
            #expect(parsed.packages.last?.isDownloaded == true)
        }
    }

    // MARK: 3. Root ID Change -> Separate Index, Rebuilt

    @Test
    func `root id change uses a separate index directory and rebuilds independently`() throws {
        try DataAreaSandbox.with("index-root-id") { sandbox in
            let areaLocal = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
            let areaA = try sandbox.setup(sandbox.environment(iCloud: true, token: DataAreaSandbox.tokenA, syncEnabled: true)).area
            let areaB = try sandbox.setup(sandbox.environment(iCloud: true, token: DataAreaSandbox.tokenB, syncEnabled: true)).area

            let localIndexURL = ConversationIndex.defaultFileURL(for: areaLocal)
            let aIndexURL = ConversationIndex.defaultFileURL(for: areaA)
            let bIndexURL = ConversationIndex.defaultFileURL(for: areaB)

            #expect(localIndexURL != aIndexURL && aIndexURL != bIndexURL && localIndexURL != bIndexURL)
            #expect(localIndexURL.path.contains("/Index/local/index.sqlite"))
            #expect(aIndexURL.path.contains("/Index/\(areaA.identity)/index.sqlite"))
            #expect(bIndexURL.path.contains("/Index/\(areaB.identity)/index.sqlite"))

            let idLocal = F.newId()
            let idCloud = F.newId()
            try Self.writeConversation(id: idLocal, title: "Local Only", messages: [("u1", "user", "local")], creationMs: F.creationMs, root: areaLocal.conversationsURL)
            try Self.writeConversation(id: idCloud, title: "Cloud Account", messages: [("u1", "user", "cloud")], creationMs: F.creationMs + 1000, root: areaA.conversationsURL)

            let idxLocal = try ConversationIndex(fileURL: localIndexURL, rootIdentity: areaLocal.identity)
            let recLocal = ConversationIndexReconciler(area: areaLocal, index: idxLocal)
            _ = recLocal.reconcileNow(progressive: true)
            #expect(try idxLocal.allEntries().map(\.id) == [idLocal])

            // Account switch from A to B gets a separate, clean index that rebuilds from scratch.
            let idxB = try ConversationIndex(fileURL: bIndexURL, rootIdentity: areaB.identity)
            #expect(idxB.needsFullRebuild, "new root identity starts with a fresh index needing full rebuild")
            let recB = ConversationIndexReconciler(area: areaB, index: idxB)
            _ = recB.reconcileNow(progressive: true)
            #expect(try idxB.allEntries().map(\.id) == [idCloud])
            #expect(try idxLocal.allEntries().map(\.id) == [idLocal], "previous root index stays isolated")

            // Copying another root's index.sqlite into B's path triggers mismatch detection and rebuild.
            recB.stopAndWait()
            idxB.close()
            try FileManager.default.removeItem(at: bIndexURL)
            try FileManager.default.copyItem(at: localIndexURL, to: bIndexURL)
            let reopenedB = try ConversationIndex(fileURL: bIndexURL, rootIdentity: areaB.identity)
            #expect(reopenedB.needsFullRebuild && reopenedB.rebuildCount == 1, "root_id mismatch inside sqlite forces rebuild")

            reopenedB.close()
            recLocal.stopAndWait()
            idxLocal.close()
        }
    }

    // MARK: 4. Static FDConvStore.describe on Not-Downloaded Package (Ato 5738 Item 1)

    @Test
    func `static describe on not-downloaded package records in Local, requests download, flushes on arrival, and keeps record on write failure`() async throws {
        try await DataAreaSandbox.withAsync("pending-edit-storage") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            let id = F.newId()
            let creation = ConvArea.creation()
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            let placeholder = try F.placeholder(for: package)

            // Static FDConvStore.describe on a not-downloaded package saves to Local/pending-info-edits.json and requests download.
            let done = OSAllocatedUnfairLock(initialState: false)
            FDConvStore.describe(
                ConversationInfo(title: "Renamed Offline", icon: .emoji("🦊"), isFavorite: true),
                conversationId: id,
                creation: creation,
                root: root,
            ) { error in
                #expect(error == nil)
                done.withLock { $0 = true }
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { done.withLock { $0 } }
            try await DataAreaQueue.conversation(id).perform {}

            let pendingFile = PendingConversationEdits.fileURL(root: root)
            #expect(F.exists(pendingFile), "pending edit persisted in Local/")
            #expect(!DataAreaRegistry.isInside(pendingFile, folder: area.rootURL), "never inside the data area")
            #expect(downloads.all.contains(package.lastPathComponent), "download requested")
            let recorded = PendingConversationEdits.all(in: pendingFile)
            #expect(recorded.count == 1)
            #expect(recorded.first?.title == "Renamed Offline")
            #expect(recorded.first?.icon == .emoji("🦊"))
            #expect(recorded.first?.isFavorite == true)

            // Package arrives, but area is read-only -> flush fails and local record MUST NOT be removed!
            try Self.writeConversation(id: id, title: "Original Title", messages: [("u1", "user", "hello")], creationMs: F.creationMs, root: root)
            try FileManager.default.removeItem(at: placeholder)
            area.access = .readOnly(formatVersion: 99)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            #expect(throws: (any Error).self) {
                try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: relPath, root: root)
            }
            #expect(F.exists(pendingFile) && PendingConversationEdits.all(in: pendingFile).count == 1, "local record kept when write fails")

            // Area writable again -> reconciler flushes pending edit into conversation.jsonl and removes local record.
            area.access = .readWrite
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)
            let stats = reconciler.reconcileNow(progressive: true)
            #expect(stats.flushedPendingEditsCount == 1)
            #expect(!F.exists(pendingFile), "local record removed only after successful write")

            let contents = try ConvArea.contents(package)
            let info = ConversationInfo(contents: contents)
            #expect(info.title == "Renamed Offline")
            #expect(info.icon == .emoji("🦊"))
            #expect(info.isFavorite == true)
            let entry = try #require(try index.entry(id: id))
            #expect(entry.title == "Renamed Offline" && entry.isFavorite && entry.isDownloaded)

            reconciler.stopAndWait()
            index.close()
        }
    }

    // MARK: 5. Open Conversation Async Write Failure: Retry + Reload From File (Ato 5738 Item 1)

    @Test @MainActor
    func `open conversation write failure retries once, succeeds on transient error, and reloads from file on persistent failure`() async throws {
        try await DataAreaSandbox.withAsync("write-failure-reload") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            let creation = ConvArea.creation()
            let package = try Self.writeConversation(
                id: id, title: "Committed Title", isFavorite: false,
                messages: [("u1", "user", "hello")], creationMs: F.creationMs, root: root,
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
            #expect(store.info.title == "Committed Title")

            // Case 1: Transient failure on attempt 1 -> retried on attempt 2 -> succeeds on disk!
            let transientAttempts = DataAreaNotes<Int>()
            FDConvStore.beforeAsyncFileWrite = { convId, attempt in
                guard convId == id else { return }
                transientAttempts.add(attempt)
                if attempt == 1 { throw CocoaError(.fileWriteUnknown) }
            }
            let succeeded = OSAllocatedUnfairLock(initialState: false)
            store.onAsyncWriteSucceeded = { succeeded.withLock { $0 = true } }
            try store.describe(ConversationInfo(title: "Retried Success"))
            try await ConvTest.waitUntil(timeout: .seconds(15)) { succeeded.withLock { $0 } }
            #expect(transientAttempts.all == [1, 2], "failed attempt 1 was retried and succeeded on attempt 2")
            #expect(store.info.title == "Retried Success")
            #expect(ConversationInfo(contents: try ConvArea.contents(package)).title == "Retried Success")

            // Case 2: Persistent failure on every attempt -> retried, then reloaded from file so memory == disk!
            let permanentAttempts = DataAreaNotes<Int>()
            FDConvStore.beforeAsyncFileWrite = { convId, attempt in
                guard convId == id else { return }
                permanentAttempts.add(attempt)
                throw CocoaError(.fileWriteNoPermission)
            }
            let reloaded = OSAllocatedUnfairLock(initialState: false)
            store.onReloadedFromFile = { reloaded.withLock { $0 = true } }
            try store.describe(ConversationInfo(title: "Must Not Stick In Memory", isFavorite: true))
            #expect(store.info.title == "Must Not Stick In Memory", "optimistically in memory before background write fails")
            try await ConvTest.waitUntil(timeout: .seconds(15)) { reloaded.withLock { $0 } }
            #expect(permanentAttempts.all == [1, 2], "retried at least once before giving up")
            #expect(store.info.title == "Retried Success", "memory reloaded from file; never keeps what file lacks")
            #expect(store.info.isFavorite == false)
            #expect(ConversationInfo(contents: try ConvArea.contents(package)).title == "Retried Success")
        }
    }

    // MARK: 6. Large Library Benchmark (3000-Conversation Fixture + Synthetic Multi-Month Benchmark)

    @Test
    func `large library: build index for 3000-conversation fixture and record full and incremental no-op timings`() throws {
        guard FDConv.fixtureDirectory("large") != nil else {
            FDConv.report("fdconv index large: skipped, no large library in /tmp/fdconv-fixtures/large, .airbuild/fd6-fixtures/large or .fd6-fixtures/large")
            return
        }
        try DataAreaSandbox.with("index-large-3000") { sandbox in
            let fixture = try #require(try ConversationFixtureTests.open("large"))
            defer {
                fixture.reader.close()
                try? FileManager.default.removeItem(at: fixture.directory)
            }
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL

            let convertStart = ContinuousClock.now
            let lookup = try fixture.reader.legacyModelLookup()
            let ids = try fixture.reader.legacyConversationIdentifiers()
            var expectedPackages = 0
            var expectedMarkers = 0
            for id in ids {
                guard let snapshot = try fixture.reader.legacyConversationSnapshot(identifier: id) else { continue }
                let converted = try LegacyConversationConverter.convert(snapshot, models: lookup)
                try converted.write(toRoot: root)
                if converted.isDeleted { expectedMarkers += 1 } else { expectedPackages += 1 }
            }
            let convertSeconds = ConversationFixtureTests.seconds(convertStart)

            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)

            let fullStart = ContinuousClock.now
            let fullStats = reconciler.reconcileNow(progressive: true)
            let fullSeconds = ConversationFixtureTests.seconds(fullStart)

            let noopStart = ContinuousClock.now
            let noopStats = reconciler.reconcileNow(progressive: false)
            let noopSeconds = ConversationFixtureTests.seconds(noopStart)

            let indexed = try index.allEntries()
            let ftsRows = try index.fullTextTotalRowCount()
            #expect(indexed.count == expectedPackages)
            #expect(fullStats.parsedCount == expectedPackages)
            #expect(noopStats.parsedCount == 0 && noopStats.skippedUnchangedCount == expectedPackages)
            #expect(ftsRows > 0)

            FDConv.report(
                "fdconv index large: \(expectedPackages) packages (\(expectedMarkers) markers), \(ftsRows) FTS rows, \(fullStats.monthOrder.count) months; "
                    + "full build \(ConversationFixtureTests.format(fullSeconds)) s, incremental no-op \(ConversationFixtureTests.format(noopSeconds)) s "
                    + "(convert \(ConversationFixtureTests.format(convertSeconds)) s)",
            )
            reconciler.stopAndWait()
            index.close()
        }
    }

    @Test
    func `synthetic multi-month library: full build newest-month-first and incremental no-op timings`() throws {
        try DataAreaSandbox.with("index-synthetic") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let baseMs: Int64 = 1_760_000_000_000
            let total = 60
            for i in 0 ..< total {
                let ms = baseMs + Int64(i) * 86_400_000 * 3
                try Self.writeConversation(
                    id: F.newId(),
                    title: "Synthetic \(i)",
                    icon: .emoji("💬"),
                    isFavorite: i % 10 == 0,
                    messages: [
                        ("u-\(i)", "user", "Question number \(i) about indexing"),
                        ("a-\(i)", "assistant", "Answer number \(i) with searchable keyword alpha\(i)"),
                    ],
                    creationMs: ms,
                    root: root,
                )
            }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)

            let fullStart = ContinuousClock.now
            let fullStats = reconciler.reconcileNow(progressive: true)
            let fullSeconds = ConversationFixtureTests.seconds(fullStart)

            let noopStart = ContinuousClock.now
            let noopStats = reconciler.reconcileNow(progressive: false)
            let noopSeconds = ConversationFixtureTests.seconds(noopStart)

            #expect(fullStats.parsedCount == total)
            #expect(fullStats.monthOrder == fullStats.monthOrder.sorted(by: >), "months processed newest first")
            #expect(noopStats.parsedCount == 0 && noopStats.skippedUnchangedCount == total)
            #expect(try index.allEntries().count == total)
            #expect(try index.searchFullText("alpha42").count == 1)
            FDConv.report(
                "fdconv index synthetic: \(total) packages, \(fullStats.monthOrder.count) months; "
                    + "full build \(ConversationFixtureTests.format(fullSeconds)) s, incremental no-op \(ConversationFixtureTests.format(noopSeconds)) s",
            )
            reconciler.stopAndWait()
            index.close()
        }
    }

    // MARK: 7. Schema v2 message_fts_map Rebuild & Lifecycle Parity

    private static func sqliteScalarInt(at url: URL, sql: String) throws -> Int {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw ConversationIndex.IndexError(code: rc, message: "cannot open sqlite file")
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prep == SQLITE_OK, let stmt else {
            throw ConversationIndex.IndexError(code: prep, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else {
            throw ConversationIndex.IndexError(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    @Test
    func `opening a legacy schema v1 index without message_fts_map automatically rebuilds to schema v2`() throws {
        try DataAreaSandbox.with("index-schema-v1-to-v2") { sandbox in
            let area = try ConvArea.area(sandbox)
            let indexURL = ConversationIndex.defaultFileURL(for: area)
            try FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let convId = F.newId()
            let creationMs: Int64 = 1_767_571_200_000
            try Self.writeConversation(
                id: convId,
                title: "Schema Upgrade Check",
                messages: [
                    ("u1", "user", "Verify schema migration from v1 to v2"),
                    ("a1", "assistant", "Indexed message_fts_map keeps FTS replacements fast."),
                ],
                creationMs: creationMs,
                root: area.conversationsURL,
            )

            // Create a genuine schema v1 index.sqlite (user_version = 1, NO message_fts_map table).
            var v1db: OpaquePointer?
            #expect(sqlite3_open_v2(indexURL.path, &v1db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
            let v1SQL = """
                PRAGMA journal_mode = WAL;
                CREATE TABLE index_meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
                CREATE TABLE deleted_markers (id TEXT PRIMARY KEY NOT NULL);
                CREATE TABLE conversations (
                    id TEXT PRIMARY KEY NOT NULL, original_id TEXT NOT NULL, package_path TEXT NOT NULL,
                    created_ms INTEGER NOT NULL, title TEXT, icon_kind TEXT, icon_value TEXT, icon_data BLOB,
                    is_favorite INTEGER NOT NULL DEFAULT 0, auto_rename INTEGER NOT NULL DEFAULT 1,
                    last_activity_ms INTEGER NOT NULL, last_message_preview TEXT, row_count INTEGER NOT NULL DEFAULT 0,
                    has_chat_messages INTEGER NOT NULL DEFAULT 0, jsonl_size INTEGER NOT NULL DEFAULT -1,
                    jsonl_mtime_ms INTEGER NOT NULL DEFAULT -1, is_downloaded INTEGER NOT NULL DEFAULT 0
                );
                CREATE VIRTUAL TABLE message_fts USING fts5(
                    conversation_id UNINDEXED, message_id UNINDEXED, role UNINDEXED, created_ms UNINDEXED,
                    content, tokenize = 'unicode61'
                );
                INSERT INTO index_meta (key, value) VALUES ('root_id', '\(area.identity)');
                PRAGMA user_version = 1;
                """
            #expect(sqlite3_exec(v1db, v1SQL, nil, nil, nil) == SQLITE_OK)
            sqlite3_close_v2(v1db)

            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "PRAGMA user_version") == 1)
            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'message_fts_map'") == 0)

            // Opening with current ConversationIndex wipes and rebuilds cleanly to current schema version without touching the data area.
            let dataAreaBefore = DataAreaSandbox.snapshot(of: area.rootURL)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            #expect(index.schemaVersion == ConversationIndex.currentSchemaVersion)
            #expect(index.needsFullRebuild)
            #expect(index.rebuildCount == 1)

            let reconciler = ConversationIndexReconciler(area: area, index: index)
            let stats = reconciler.reconcileNow(progressive: true)
            #expect(stats.parsedCount == 1)
            #expect(!index.needsFullRebuild)
            #expect(try index.fullTextRowCount(conversationId: convId) == 2)
            #expect(try index.fullTextTotalRowCount() == 2)
            #expect(try index.searchFullText("message_fts_map").map(\.conversationId) == [convId])
            reconciler.stopAndWait()
            index.close()

            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "PRAGMA user_version") == ConversationIndex.currentSchemaVersion)
            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'message_fts_map'") == 1)
            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_message_fts_map_conversation'") == 1)
            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM message_fts") == 2)
            #expect(try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM message_fts_map") == 2)
            #expect(DataAreaSandbox.snapshot(of: area.rootURL) == dataAreaBefore)

            // Reopening the rebuilt v2 database requires no rebuild.
            let reopened = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            #expect(!reopened.needsFullRebuild && reopened.rebuildCount == 0)
            reopened.close()
        }
    }

    @Test
    func `indexed message_fts_map preserves exact parity across upsert, repeated replaceFTS, uppercase ids, delete by id, and delete by packagePath`() throws {
        try DataAreaSandbox.with("index-fts-map-parity") { sandbox in
            let area = try ConvArea.area(sandbox)
            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            defer { index.close() }

            func assertParity(_ expectedTotal: Int, perConv: [(id: String, count: Int)]) throws {
                let ftsTotal = try index.fullTextTotalRowCount()
                let rawFTSTotal = try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM message_fts")
                let rawMapTotal = try Self.sqliteScalarInt(at: indexURL, sql: "SELECT count(*) FROM message_fts_map")
                let joinedTotal = try Self.sqliteScalarInt(
                    at: indexURL,
                    sql: "SELECT count(*) FROM message_fts f INNER JOIN message_fts_map m ON f.rowid = m.fts_rowid AND f.conversation_id = m.conversation_id",
                )
                #expect(ftsTotal == expectedTotal)
                #expect(rawFTSTotal == expectedTotal)
                #expect(rawMapTotal == expectedTotal)
                #expect(joinedTotal == expectedTotal, "every FTS row matches its message_fts_map rowid and conversation_id")
                for check in perConv {
                    #expect(try index.fullTextRowCount(conversationId: check.id) == check.count)
                    #expect(try index.fullTextRowCount(conversationId: check.id.uppercased()) == check.count)
                }
            }

            let entryA = ConversationIndexEntry(
                id: "CONV-AAA-1111",
                originalId: "CONV-AAA-1111",
                packagePath: "2026-01/2026-01-05/10-00-00-convaaa1.fdconv",
                createdMs: 1_767_600_000_000,
                title: "Alpha",
                isDownloaded: true,
            )
            let entryB = ConversationIndexEntry(
                id: "conv-bbb-2222",
                packagePath: "2026-01/2026-01-05/10-01-00-convbbb2.fdconv",
                createdMs: 1_767_600_060_000,
                title: "Beta",
                isDownloaded: true,
            )
            let entryC = ConversationIndexEntry(
                id: "conv-ccc-3333",
                packagePath: "2026-01/2026-01-05/10-02-00-convccc3.fdconv",
                createdMs: 1_767_600_120_000,
                title: "Gamma",
                isDownloaded: true,
            )

            // 1. Initial batch insert across three conversations (including uppercase conversationId input).
            try index.upsertBatch([
                .init(
                    entry: entryA,
                    messages: [
                        .init(conversationId: "CONV-AAA-1111", messageId: "a-m1", role: "user", createdMs: 1, content: "obsidian falcon initial"),
                        .init(conversationId: "CONV-AAA-1111", messageId: "a-m2", role: "assistant", createdMs: 2, content: "emerald river response"),
                    ],
                    replaceFTS: true,
                ),
                .init(
                    entry: entryB,
                    messages: [
                        .init(conversationId: entryB.id, messageId: "b-m1", role: "user", createdMs: 3, content: "sapphire mountain query"),
                    ],
                    replaceFTS: true,
                ),
                .init(
                    entry: entryC,
                    messages: [
                        .init(conversationId: entryC.id, messageId: "c-m1", role: "user", createdMs: 4, content: "amber desert question"),
                        .init(conversationId: entryC.id, messageId: "c-m2", role: "assistant", createdMs: 5, content: "cobalt ocean reply"),
                    ],
                    replaceFTS: true,
                ),
            ], removingIds: [])
            try assertParity(5, perConv: [(entryA.id, 2), (entryB.id, 1), (entryC.id, 2)])
            #expect(try index.searchFullText("obsidian").map(\.conversationId) == ["conv-aaa-1111"])

            // 2. Repeated replaceFTS updates on convA (uppercase entry.id mutated post-init, then empty, then restored).
            var mutatedA = entryA
            mutatedA.id = "CONV-AAA-1111"
            try index.upsert(
                mutatedA,
                messages: [
                    .init(conversationId: "CONV-AAA-1111", messageId: "a-m3", role: "user", createdMs: 6, content: "crimson comet revised"),
                ],
                replaceFTS: true,
            )
            try assertParity(4, perConv: [(entryA.id, 1), (entryB.id, 1), (entryC.id, 2)])
            #expect(try index.searchFullText("obsidian").isEmpty, "stale FTS text removed on replaceFTS")
            #expect(try index.searchFullText("crimson").map(\.conversationId) == ["conv-aaa-1111"])

            try index.upsert(mutatedA, messages: [], replaceFTS: true)
            try assertParity(3, perConv: [(entryA.id, 0), (entryB.id, 1), (entryC.id, 2)])
            #expect(try index.searchFullText("crimson").isEmpty)

            try index.upsert(
                mutatedA,
                messages: [
                    .init(conversationId: "CONV-AAA-1111", messageId: "a-m4", role: "user", createdMs: 7, content: "violet nebula restored"),
                    .init(conversationId: "CONV-AAA-1111", messageId: "a-m5", role: "assistant", createdMs: 8, content: "silver aurora followup"),
                    .init(conversationId: "CONV-AAA-1111", messageId: "a-m6", role: "user", createdMs: 9, content: "golden horizon closing"),
                ],
                replaceFTS: true,
            )
            try assertParity(6, perConv: [(entryA.id, 3), (entryB.id, 1), (entryC.id, 2)])
            #expect(try index.searchFullText("nebula").map(\.conversationId) == ["conv-aaa-1111"])

            // 3. Delete convA by uppercase id.
            try index.delete(ids: ["CONV-AAA-1111"])
            try assertParity(3, perConv: [(entryA.id, 0), (entryB.id, 1), (entryC.id, 2)])
            #expect(try index.searchFullText("nebula").isEmpty)
            #expect(try index.searchFullText("sapphire").map(\.conversationId) == [entryB.id])

            // 4. Delete convB by packagePath.
            try index.delete(packagePath: entryB.packagePath)
            try assertParity(2, perConv: [(entryA.id, 0), (entryB.id, 0), (entryC.id, 2)])
            #expect(try index.searchFullText("sapphire").isEmpty)
            #expect(try index.searchFullText("cobalt").map(\.conversationId) == [entryC.id])

            // 5. Delete final convC via upsertBatch removal -> 0 rows in both tables.
            try index.upsertBatch([], removingIds: [entryC.id.uppercased()])
            try assertParity(0, perConv: [(entryA.id, 0), (entryB.id, 0), (entryC.id, 0)])
            #expect(try index.searchFullText("cobalt").isEmpty)
        }
    }

    // MARK: 8. Assistant Image-Only & Text+Image Indexing

    @Test
    func `indexing image-only and text-plus-image assistant replies counts rows without placeholder noise in preview or FTS`() throws {
        try DataAreaSandbox.with("index-assistant-images") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let convId = F.newId()
            let creationMs: Int64 = 1_767_700_000_000
            let package = ConversationPackage.packageURL(root: root, conversationId: convId, creationMilliseconds: creationMs)
            try FileManager.default.createDirectory(at: package.appendingPathComponent("attachments", isDirectory: true), withIntermediateDirectories: true)

            let imageBlock = PIContentBlock.image(PIImageContent(
                data: "", mimeType: "image/png",
                fd: BlockFD(file: "deadbeef.png", preview: "deadbeef.png", name: "Generated Image", bytes: 128, id: UUID().uuidString),
            ))
            var jsonlData = try ConversationFileWriter.newFile(
                header: PISessionHeader(id: convId, timestamp: ConversationTimestamp.string(milliseconds: creationMs)),
            )
            let entriesToWrite: [ConversationEntry] = [
                ConvArea.user("u1", parent: nil, ms: creationMs + 1, text: "Paint a sunset"),
                ConversationEntry(
                    id: "a1", parentId: "u1", timestamp: ConversationTimestamp.string(milliseconds: creationMs + 2),
                    body: .message(.assistant(PIAssistantMessage(
                        content: [imageBlock], api: "openai-completions", provider: "openrouter", model: "gemini-image",
                        stopReason: "stop", timestamp: creationMs + 2,
                    ))),
                ),
                ConvArea.user("u2", parent: "a1", ms: creationMs + 3, text: "Add a lighthouse"),
                ConversationEntry(
                    id: "a2", parentId: "u2", timestamp: ConversationTimestamp.string(milliseconds: creationMs + 4),
                    body: .message(.assistant(PIAssistantMessage(
                        content: [.text(PITextContent(text: "Here is the crimson lighthouse illustration.")), imageBlock],
                        api: "openai-completions", provider: "openrouter", model: "gemini-image",
                        stopReason: "stop", timestamp: creationMs + 4,
                    ))),
                ),
                ConvArea.user("u3", parent: "a2", ms: creationMs + 5, text: "One more without caption"),
                ConversationEntry(
                    id: "a3", parentId: "u3", timestamp: ConversationTimestamp.string(milliseconds: creationMs + 6),
                    body: .message(.assistant(PIAssistantMessage(
                        content: [imageBlock], api: "openai-completions", provider: "openrouter", model: "gemini-image",
                        stopReason: "stop", timestamp: creationMs + 6,
                    ))),
                ),
            ]
            for entry in entriesToWrite {
                jsonlData = try ConversationFileWriter.appending(entry, to: jsonlData)
            }
            try jsonlData.write(to: ConversationPackage.jsonlURL(package: package))

            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let outcome = ConversationPackageIndexer.parse(
                jsonlData: jsonlData, packageURL: package, relativePath: relPath,
                jsonlSize: Int64(jsonlData.count), jsonlMtimeMs: creationMs + 6, deletedIds: [],
            )
            guard case let .parsed(entry, ftsMessages) = outcome else {
                Issue.record("expected parsed outcome")
                return
            }
            // All 6 rows (3 user + 2 image-only assistant + 1 text+image assistant) are counted.
            #expect(entry.rowCount == 6 && entry.hasChatMessages)
            // Preview stays on the last message that has real text ("One more without caption"), never "Received an image".
            #expect(entry.lastMessagePreview == "One more without caption")
            // FTS indexes only messages with real text (3 user + 1 text+image assistant = 4), zero placeholder noise.
            #expect(ftsMessages.count == 4)
            #expect(ftsMessages.allSatisfy { !$0.content.contains("Received an image") && !$0.content.contains("Empty message") })

            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            defer { index.close() }
            try index.upsert(entry, messages: ftsMessages, replaceFTS: true)
            #expect(try index.searchFullText("crimson").map(\.messageId) == ["a2"])
            #expect(Set(try index.searchFullText("lighthouse").map(\.messageId)) == ["u2", "a2"])
            #expect(try index.searchFullText("Received").isEmpty)
        }
    }

    @Test
    func `schema v3 tracks chat/visible activity counts and hybrid search handles CJK, substrings, and FTS/LIKE punctuation`() throws {
        try DataAreaSandbox.with("index-v3-hybrid-search") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let baseMs: Int64 = 1_766_300_000_000

            let convA = F.newId()
            let convB = F.newId()

            try Self.writeConversation(
                id: convA,
                title: "Engineering Notes",
                messages: [
                    ("a-u1", "user", "Compare C++20 modules and 100%_exact spotlight matching"),
                    ("a-a1", "assistant", "我们定的价格是 42 元，支持 \"quoted\" AND NOT operators"),
                ],
                creationMs: baseMs,
                root: root,
            )
            try Self.writeConversation(
                id: convB,
                title: "Second Thread",
                messages: [
                    ("b-u1", "user", "Spotlight search check"),
                    ("b-a1", "assistant", "Thinking finished without output any content."),
                ],
                creationMs: baseMs + 10_000,
                root: root,
            )

            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)
            _ = reconciler.reconcileNow(progressive: false)
            reconciler.stopAndWait()

            // Verify schema v3 chat/visible message counts and timestamps persisted and reload cleanly.
            let entries = try index.allEntries()
            let byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            let entryA = try #require(byId[convA])
            let entryB = try #require(byId[convB])
            #expect(entryA.chatMessageCount == 2)
            #expect(entryA.visibleChatMessageCount == 2)
            #expect(entryA.latestChatMessageMs == baseMs + 2)
            #expect(entryA.latestVisibleChatMessageMs == baseMs + 2)

            // convB has 2 chat messages, where b-a1 is the empty-reply placeholder (hidden from visible count).
            #expect(entryB.chatMessageCount == 2)
            #expect(entryB.visibleChatMessageCount == 1)
            #expect(entryB.latestChatMessageMs == baseMs + 10_002)
            #expect(entryB.latestVisibleChatMessageMs == baseMs + 10_001)

            // Hybrid searchMessages handles CJK substrings, mid-word substrings, FTS operators, and SQL LIKE wildcards.
            #expect(try index.searchMessages(matching: "价格").map(\.conversationId) == [convA])
            #expect(try index.searchMessages(matching: "C++20").map(\.conversationId) == [convA])
            #expect(try index.searchMessages(matching: "100%_exact").map(\.conversationId) == [convA])
            #expect(try index.searchMessages(matching: "\"quoted\" AND NOT").map(\.conversationId) == [convA])
            let lightMatches = try index.searchMessages(matching: "light")
            #expect(lightMatches.map(\.conversationId) == [convB, convA])

            // Multi-term AND within a single message (matching ConversationSearch.matches semantics) + fullwidth-to-halfwidth.
            #expect(try index.searchConversationIds(matchingAllTerms: ["C++20", "spotlight"]) == [convA])
            #expect(try index.searchConversationIds(matchingAllTerms: ["Ｃ++２０", "light"]) == [convA])
            #expect(try index.searchConversationIds(matchingAllTerms: ["价格", "\"quoted\""]) == [convA])
            #expect(try index.searchConversationIds(matchingAllTerms: ["light"]) == [convA, convB])
            #expect(try index.searchConversationIds(matchingAllTerms: ["C++20", "价格"]).isEmpty, "terms split across separate messages do not match a single message")
            #expect(try index.searchConversationIds(matchingAllTerms: ["100%_missing"]).isEmpty)

            index.close()

            // Reopen from SQLite and confirm v3 columns round-trip intact.
            let reopened = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            defer { reopened.close() }
            let reloadedB = try #require(try reopened.allEntries().first { $0.id == convB })
            #expect(reloadedB.chatMessageCount == 2)
            #expect(reloadedB.visibleChatMessageCount == 1)
            #expect(reloadedB.latestVisibleChatMessageMs == baseMs + 10_001)
        }
    }
}
