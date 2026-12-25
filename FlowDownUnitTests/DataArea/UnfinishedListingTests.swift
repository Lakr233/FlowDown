import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import UniformTypeIdentifiers

/// The list after an index that was not finished or is outdated, and an older offline rename.
@Suite(.serialized, .globalAppState)
struct UnfinishedListingTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias F = DataAreaFixtures

    // MARK: The List After an Unfinished or Outdated Index

    static func entry(_ id: String) -> ConversationIndexEntry {
        ConversationIndexEntry(id: id, packagePath: ConversationPackage.relativePath(conversationId: id, creationMilliseconds: F.creationMs), createdMs: F.creationMs, title: "Here", isDownloaded: true)
    }

    @Test(arguments: [false, true])
    func `an index whose first build was interrupted is built again`(isFinished: Bool) throws {
        try DataAreaSandbox.with("index-interrupted") { sandbox in
            let area = try ConvArea.area(sandbox)
            let url = ConversationIndex.defaultFileURL(for: area)
            let index = try ConversationIndex(fileURL: url, rootIdentity: area.identity)
            #expect(index.needsFullRebuild)
            try index.upsert(Self.entry(F.newId()))
            if isFinished { index.markRebuildCompleted() }
            index.close()
            let reopened = try ConversationIndex(fileURL: url, rootIdentity: area.identity)
            defer { reopened.close() }
            FDConv.report("index, first build finished: \(isFinished); opened again it needs a full build: \(reopened.needsFullRebuild)")
            // The case isFinished == true is the control.
            #expect(reopened.needsFullRebuild == !isFinished, "needs a full build: \(reopened.needsFullRebuild)")
        }
    }

    @Test
    func `an outdated index that was emptied and not built again is built at the next opening`() throws {
        try DataAreaSandbox.with("index-outdated") { sandbox in
            let area = try ConvArea.area(sandbox)
            let url = ConversationIndex.defaultFileURL(for: area)
            let old = try ConversationIndex(fileURL: url, rootIdentity: area.identity, schemaVersion: ConversationIndex.currentSchemaVersion - 1)
            try old.upsert(Self.entry(F.newId()))
            old.markRebuildCompleted()
            old.close()
            let first = try ConversationIndex(fileURL: url, rootIdentity: area.identity)
            #expect(first.needsFullRebuild && first.rebuildCount == 1, "emptied, as its version is another")
            first.close()
            let second = try ConversationIndex(fileURL: url, rootIdentity: area.identity)
            defer { second.close() }
            let rows = try second.allEntries().count
            FDConv.report("outdated index, second opening: needs a full build \(second.needsFullRebuild), rows \(rows)")
            #expect(second.needsFullRebuild, "needs a full build: \(second.needsFullRebuild); rows: \(rows)")
        }
    }

    #if !targetEnvironment(macCatalyst)
        typealias Device = FilesRequestTests.Device

        /// iCloud's listing, which comes when the test says so.
        final class LateListing: DataAreaPackageScanner, @unchecked Sendable {
            private let lock = NSLock()
            private var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
            private var started = false

            var isStarted: Bool { lock.withLock { started } }
            func scan() -> DataAreaDiscovery { DataAreaDiscovery() }
            func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {
                lock.withLock {
                    self.onUpdate = onUpdate
                    started = true
                }
            }

            func triggerScan() {}
            func stop() { lock.withLock { onUpdate = nil } }
            func arrive(_ discovery: DataAreaDiscovery) { lock.withLock { onUpdate }?(discovery) }
        }

        /// A device with its data in iCloud (a folder of the test), the app not running.
        @MainActor
        static func withDevice(_ label: String, _ body: @MainActor (Device) async throws -> Void) async throws {
            let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
            let originalScanner = ConversationManager.makePackageScanner
            let device = try Device(label)
            await device.quit()
            @MainActor func end() async {
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
                ChatSelection.shared.select(.none)
                await AppDataArea.mainTurns()
                await device.finish()
                ConversationManager.prepareDataAreaAtLaunch = originalPrepare
                ConversationManager.makePackageScanner = originalScanner
            }
            do { try await body(device) } catch {
                await end()
                throw error
            }
            await end()
        }

        /// The process starts, in front or behind: it opens the data and lists nothing yet.
        @MainActor
        static func startProcess(_ d: Device) async throws {
            let (sandbox, group) = (d.sandbox, d.group)
            FDConvDataArea.directoriesProvider = { sandbox.directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.fileProviderContainerURLProvider = { group }
            ConversationManager.fileProviderContainerURLProvider = { group }
            FDConvDataArea.environmentProvider = { sandbox.environment(iCloud: true, syncEnabled: $0) }
            FDConvSession.packageRootSource = .init(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })
            let opened = try await DataAreaQueue.shared.perform { try FDConvDataArea.reopen(post: false) }
            sandbox.track(opened.area)
            d.area = opened.area
            #expect(opened.area.kind == .iCloud)
        }

        /// The app's launch lists its conversations, up to where it waits for iCloud's listing.
        @MainActor
        static func listConversations() async throws -> LateListing {
            let listing = LateListing()
            ConversationManager.makePackageScanner = { _ in listing }
            ConversationManager.listConversationFilesAtLaunch()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { listing.isStarted }
            await AppDataArea.mainTurns()
            return listing
        }

        static func disk(_ area: any DataArea) -> DataAreaDiscovery {
            LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
        }

        /// iCloud's listing arrives with what is on disk, and the list takes it.
        @MainActor
        static func arrive(_ listing: LateListing, _ d: Device) async {
            listing.arrive(disk(d.area))
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
            await ConversationManager.shared.conversationFilesListed()
            await AppDataArea.mainTurns()
        }

        @MainActor
        static func write(_ title: String, ms: Int64 = F.creationMs, _ d: Device) throws -> String {
            let id = F.newId()
            try ConversationIndexTests.writeConversation(id: id, title: title, messages: [("u1", "user", "question"), ("a1", "assistant", "answer")], creationMs: ms, root: d.area.conversationsURL)
            return id
        }

        enum Before: String, Sendable { case interruptedBuild, emptiedInBackground, finishedBuild }

        /// The app is opened, one conversation on disk, before iCloud has listed anything; what the person sees then.
        @MainActor
        static func openBeforeICloudListed(after before: Before) async throws {
            try await withDevice("list-\(before.rawValue)") { d in
                let manager = ConversationManager.shared
                try await startProcess(d)
                let id = try write("Here", d)
                let first = try await listConversations()
                #expect(manager.isListingConversationFiles, "the very first launch says it is loading")
                if before != .interruptedBuild {
                    await arrive(first, d)
                    #expect(manager.conversations.value[id] != nil && !manager.isListingConversationFiles)
                }
                await d.quit()
                await AppDataArea.mainTurns()

                if before == .emptiedInBackground {
                    // The app was updated, and iOS starts it behind for a refresh before the person opens it.
                    try await startProcess(d)
                    var database: OpaquePointer?
                    #expect(sqlite3_open_v2(ConversationIndex.defaultFileURL(for: d.area).path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
                    #expect(sqlite3_exec(database, "PRAGMA user_version = \(ConversationIndex.currentSchemaVersion - 1);", nil, nil, nil) == SQLITE_OK)
                    sqlite3_close_v2(database)
                    let performer = LiveBackgroundSyncPerformer(carryOutChangesFromFiles: { _ in })
                    let result = await performer.performRefreshPass(configuration: .init(), isCancelled: { false })
                    #expect(result.skippedNeedsFullRebuild, "\(result)")
                    await d.quit()
                    await AppDataArea.mainTurns()
                }

                try await startProcess(d)
                manager.scanAll()
                let sidebar = ConversationSelectionView()
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
                let listing = try await listConversations()
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { !manager.isListingConversationFiles }
                try await Task.sleep(for: .milliseconds(500))
                await DataAreaQueue.drainAllQueues()
                await AppDataArea.mainTurns()
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
                let isLoading = manager.isListingConversationFiles
                let titles = manager.conversations.value.values.map(\.title)
                let packages = disk(d.area).packages.count
                FDConv.report("opened before iCloud listed, after \(before.rawValue): says it is loading \(isLoading); list \(titles); conversations on disk \(packages)")
                if before == .finishedBuild {
                    // The list opens it, and it is named after its first message then.
                    #expect(manager.conversations.value.values.map(\.id) == [id] && !isLoading, "\(titles), loading: \(isLoading)")
                } else {
                    #expect(isLoading, "the list is given as whole: \(titles)")
                }
                #expect(packages == 1, "conversations on disk: \(packages), one was there; list: \(titles)")
                withExtendedLifetime(sidebar) {}

                await arrive(listing, d)
                let after = manager.conversations.value.values.map(\.title)
                FDConv.report("and once iCloud listed: \(after)")
                #expect(manager.conversations.value[id] != nil, "control: there once iCloud has listed: \(after)")
            }
        }

        @Test @MainActor
        func `after a first listing that was interrupted the app says it is loading and makes no empty conversation`() async throws {
            try await Self.openBeforeICloudListed(after: .interruptedBuild)
        }

        @Test @MainActor
        func `after an update and a background refresh the app says it is loading and makes no empty conversation`() async throws {
            try await Self.openBeforeICloudListed(after: .emptiedInBackground)
        }

        @Test @MainActor
        func `control: after a finished first listing the app shows its conversations at once`() async throws {
            try await Self.openBeforeICloudListed(after: .finishedBuild)
        }

        /// A conversation from another device is on disk when iOS starts the app behind for a refresh, and the person opens
        /// the app while the refresh begins (or there is no refresh, for the control).
        @MainActor
        static func openDuringRefresh(_ name: String, refreshes: Bool) async throws {
            try await withDevice("refresh") { d in
                let manager = ConversationManager.shared
                try await startProcess(d)
                let here = try write("Here", d)
                let first = try await listConversations()
                await arrive(first, d)
                #expect(manager.conversations.value[here] != nil)
                await d.quit()
                await AppDataArea.mainTurns()

                try await startProcess(d)
                manager.scanAll()
                let new = try write("From the other device", ms: F.creationMs + 60000, d)
                let listing: LateListing
                if refreshes {
                    let late = LateListing()
                    ConversationManager.makePackageScanner = { _ in late }
                    let opened = DataAreaNotes<String>()
                    // The pass found no list to use and has opened the index itself: now the launch reads the index.
                    let performer = LiveBackgroundSyncPerformer(carryOutChangesFromFiles: { _ in })
                    let result = await performer.performRefreshPass(configuration: .init()) {
                        let queue = String(cString: __dispatch_queue_get_label(nil))
                        guard queue.hasPrefix("wiki.qaq.flowdown.index."), opened.all.isEmpty, ConversationManager.shared.files.activeReconciler == nil else { return false }
                        opened.add(queue)
                        DispatchQueue.main.async { ConversationManager.listConversationFilesAtLaunch() }
                        let deadline = Date().addingTimeInterval(10)
                        while !late.isStarted, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
                        return false
                    }
                    FDConv.report("\(name): the app opened during the refresh: \(!opened.all.isEmpty); conversations the refresh read: \(result.parsedCount)")
                    // With a refresh that uses no index of its own the launch comes after it.
                    if opened.all.isEmpty { ConversationManager.listConversationFilesAtLaunch() }
                    try await ConvTest.waitUntil(timeout: .seconds(15)) { late.isStarted }
                    listing = late
                } else {
                    listing = try await listConversations()
                }
                await AppDataArea.mainTurns()
                await arrive(listing, d)
                try? await ConvTest.waitUntil(timeout: .seconds(3)) { manager.conversations.value[new] != nil }
                let titles = manager.conversations.value.values.map(\.title)
                let isIndexed = (try? manager.files.activeIndex?.entry(id: new)) != nil
                FDConv.report("\(name): once iCloud listed, the list is \(titles); the new one is in the index: \(isIndexed)")
                #expect(manager.conversations.value[here] != nil)
                #expect(manager.conversations.value[new] != nil, "the list is \(titles); the new one is in the index: \(isIndexed)")

                await d.quit()
                await AppDataArea.mainTurns()
                try await startProcess(d)
                _ = try await listConversations()
                let later = manager.conversations.value.values.map(\.title)
                FDConv.report("\(name): after another start the list is \(later)")
                #expect(manager.conversations.value[new] != nil, "control: there after another start: \(later)")
            }
        }

        @Test @MainActor
        func `a conversation a background refresh found while the app was being opened is in the list`() async throws {
            try await Self.openDuringRefresh("opened during a refresh", refreshes: true)
        }

        @Test @MainActor
        func `control: a conversation from another device is in the list when there was no refresh`() async throws {
            try await Self.openDuringRefresh("control, no refresh", refreshes: false)
        }
    #endif

    // MARK: An Older Offline Rename

    /// Renamed here offline at 10:00 and made a favourite, renamed on another device at `otherAt`; then its package arrives.
    /// With `favouriteAfter` the favourite is a change of its own, that much later than the rename.
    static func applyOfflineRename(_ name: String, otherAt offset: Int64, favouriteAfter: Int64? = nil) throws -> ConversationInfo {
        var info = ConversationInfo()
        try DataAreaSandbox.with("rename") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let root = area.conversationsURL
            let id = F.newId()
            let here = F.creationMs + 7_200_000
            let package = try ConversationIndexTests.writeConversation(id: id, title: "First name", messages: [("u1", "user", "question")], creationMs: F.creationMs, root: root)
            let clock = ConvArea.Clock(here + offset)
            let other = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root, now: { clock.date })
            try other.describe(ConversationInfo(title: "Name from the other device"))
            try other.synchronize()
            other.close()

            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let file = PendingConversationEdits.fileURL(root: root)
            func record(_ info: ConversationInfo, at ms: Int64) throws {
                try PendingConversationEdits.record(PendingConversationEdit(conversationId: id, packagePath: path, creationMs: F.creationMs, info: info, updatedAtMs: ms), in: file)
            }
            if let favouriteAfter {
                try record(ConversationInfo(title: "Name from here"), at: here)
                try record(ConversationInfo(isFavorite: true), at: here + favouriteAfter)
            } else {
                try record(ConversationInfo(title: "Name from here", isFavorite: true), at: here)
            }
            try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: path, root: root)
            info = ConversationInfo(contents: try ConvArea.contents(package))
            let waiting = PendingConversationEdits.all(in: file).count
            FDConv.report("\(name): the title is \"\(info.title ?? "nil")\", favourite \(info.isFavorite ?? false), edits still waiting \(waiting)")
            #expect(waiting == 0, "the offline edit is done with")
            #expect(info.isFavorite == true, "control: what only this device changed is applied")
        }
        return info
    }

    @Test
    func `a newer name from another device stays when an older offline rename is applied`() throws {
        let info = try Self.applyOfflineRename("offline rename, an hour older", otherAt: 3_600_000)
        #expect(info.title == "Name from the other device", "the title is \"\(info.title ?? "nil")\"")
    }

    @Test
    func `a newer name from another device stays when only the favourite was changed here after it`() throws {
        let info = try Self.applyOfflineRename("offline rename, then a favourite", otherAt: 3_600_000, favouriteAfter: 7_200_000)
        #expect(info.title == "Name from the other device", "the title is \"\(info.title ?? "nil")\"")
    }

    @Test
    func `offline changes written by an app that knows one time for all of them are read, and the other way round`() throws {
        let known = #"[{"creationMs":1,"title":"A","updatedAtMs":5}]"#
        let edit = try #require(try JSONDecoder().decode([PendingConversationEdit].self, from: Data(known.utf8)).first)
        #expect(edit.title == "A" && edit.earlierMs == nil)
        let later = PendingConversationEdit(conversationId: nil, packagePath: nil, creationMs: 1, info: ConversationInfo(isFavorite: true), updatedAtMs: 9)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit.merging(later))) as? [String: Any])
        #expect(object["updatedAtMs"] as? Int == 9 && object["title"] as? String == "A" && (object["earlierMs"] as? [String: Int]) == ["title": 5])
    }

    @Test
    func `control: an offline rename newer than the other device's is applied`() throws {
        let info = try Self.applyOfflineRename("control, an hour newer", otherAt: -3_600_000)
        #expect(info.title == "Name from here", "the title is \"\(info.title ?? "nil")\"")
    }

    // MARK: Offline Changes Written Before Another Device's Arrive

    private static let hour: Int64 = 3_600_000

    /// Named and given a model here offline two hours after it was made, and made a favourite two hours later. Its package has
    /// arrived, without what another device did meanwhile.
    private struct Offline {
        var id: String
        var area: ICloudDataArea
        var package: URL
        var renamedAt = F.creationMs + 2 * UnfinishedListingTests.hour

        /// What was changed here is written into the package.
        func write() throws {
            let root = area.conversationsURL
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            #expect(try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: path, root: root))
            #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: root)).isEmpty)
        }
    }

    private static func withOfflineChanges(_ label: String, _ body: (Offline) throws -> Void) throws {
        try DataAreaSandbox.with(label) { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let root = area.conversationsURL
            let id = F.newId()
            let package = try ConversationIndexTests.writeConversation(
                id: id, title: "First name", messages: [("u1", "user", "question")], creationMs: F.creationMs, root: root,
            )
            let offline = Offline(id: id, area: area, package: package)
            let changes = [
                (ConversationInfo(title: "Name from here", modelId: "model-from-here"), offline.renamedAt),
                (ConversationInfo(isFavorite: true), offline.renamedAt + 2 * hour),
            ]
            for (info, ms) in changes {
                let edit = PendingConversationEdit(
                    conversationId: id, packagePath: FDConvStore.relativePath(ofPackage: package, root: root), creationMs: F.creationMs, info: info, updatedAtMs: ms,
                )
                try PendingConversationEdits.record(edit, in: PendingConversationEdits.fileURL(root: root))
            }
            try body(offline)
        }
    }

    @Test(arguments: [true, false])
    func `the last change wins when an offline one was written before another device's arrived`(otherIsLater: Bool) throws {
        try Self.withOfflineChanges("offline-first") { offline in
            // The other device has the package as it was, and changes it an hour after or before.
            let other = offline.area.rootURL.deletingLastPathComponent().appendingPathComponent("other", isDirectory: true)
            let path = try #require(FDConvStore.relativePath(ofPackage: offline.package, root: offline.area.conversationsURL))
            let package = other.appendingPathComponent(path, isDirectory: true)
            try ConversationPackage.write(jsonl: Data(contentsOf: ConversationPackage.jsonlURL(package: offline.package)), attachments: [:], to: package)
            let clock = ConvArea.Clock(offline.renamedAt + (otherIsLater ? Self.hour : -Self.hour))
            let store = try FDConvStore.open(conversationId: offline.id, creation: ConvArea.creation(), root: other, packageOverride: package, now: { clock.date })
            try store.describe(ConversationInfo(title: "Name from the other device", modelId: "model-from-the-other-device"))
            try store.synchronize()
            store.close()

            try offline.write()
            let files = try [offline.package, package].map { try Data(contentsOf: ConversationPackage.jsonlURL(package: $0)) }
            for merged in try [ConversationMerge.merge(files), ConversationMerge.merge(files.reversed())] {
                let info = ConversationInfo(contents: merged.contents)
                #expect(info.title == (otherIsLater ? "Name from the other device" : "Name from here"))
                #expect(info.modelId == (otherIsLater ? "model-from-the-other-device" : "model-from-here"))
                #expect(info.isFavorite == true)
                #expect(ConversationTree(contents: merged.contents).activeLeafId == "u1")
            }
        }
    }

    /// Its deletion arrives after the offline changes were written.
    @Test(arguments: [true, false])
    func `offline changes bring a conversation back only when it was deleted before them`(deletedAfter: Bool) throws {
        try Self.withOfflineChanges("offline-deleted") { offline in
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: offline.area), rootIdentity: offline.area.identity)
            let reconciler = ConversationIndexReconciler(area: offline.area, index: index)
            defer {
                reconciler.stopAndWait()
                index.close()
            }
            _ = reconciler.reconcileNow()
            let written = try #require(try index.entry(id: offline.id))
            #expect(written.title == "Name from here" && written.isFavorite)
            #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: offline.area.conversationsURL)).isEmpty)

            // The favourite is the last change, two hours after the name.
            let deletedAt = offline.renamedAt + (deletedAfter ? 3 : 1) * Self.hour
            let marker = ConversationDeletion.markerURL(root: offline.area.conversationsURL, conversationId: offline.id)
            try ConversationDeletion.writeMarker(at: marker, deletedAt: deletedAt)
            _ = reconciler.reconcileNow()
            #expect(try (index.entry(id: offline.id) == nil) == deletedAfter)
            #expect(F.exists(marker) == deletedAfter)
        }
    }

    @Test
    func `a change that waits for its turn has the time it was made`() throws {
        try DataAreaSandbox.with("change-waits") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let root = area.conversationsURL
            let id = F.newId()
            _ = try F.placeholder(for: ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs))

            let goOn = DispatchSemaphore(value: 0), isStored = DispatchSemaphore(value: 0)
            DataAreaQueue.conversation(id).enqueue { _ = goOn.wait(timeout: .now() + 60) }
            FDConvStore.describe(ConversationInfo(title: "Name from here"), conversationId: id, creation: ConvArea.creation(), root: root, createIfMissing: false) { _ in
                isStored.signal()
            }
            let madeBy = ConversationTimestamp.milliseconds(of: Date())
            while ConversationTimestamp.milliseconds(of: Date()) <= madeBy { usleep(1000) }
            goOn.signal()
            try #require(isStored.wait(timeout: .now() + 60) == .success)
            let edit = try #require(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: root)).first)
            #expect(edit.title == "Name from here" && edit.updatedAtMs <= madeBy)
        }
    }
}
