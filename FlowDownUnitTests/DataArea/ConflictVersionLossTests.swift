import Foundation
import os
@testable import Storage
import Testing

/// Conflict versions of a conversation. The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct ConflictVersionLossTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    // MARK: A Version That Arrives While An Earlier One Is Merged

    private static let everyMessage = ["m1", "ours", "theirs1", "theirs2"]

    @Test
    func `messages of a second device that arrive while the first conflict is merged are kept`() throws {
        let left = try Self.mergeTwoVersions(of: .package, secondArrivesMidway: true)
        #expect(left.everywhere == Self.everyMessage, "in the conversation: \(left.merged), in versions still waiting: \(left.waiting)")
    }

    @Test
    func `messages of a second device that arrive while the first conflict of the message file is merged are kept`() throws {
        let left = try Self.mergeTwoVersions(of: .messageFile, secondArrivesMidway: true)
        #expect(left.everywhere == Self.everyMessage, "in the conversation: \(left.merged), in versions still waiting: \(left.waiting)")
    }

    @Test(arguments: VersionedItem.allCases)
    func `control, two versions that are both there before the merge are both merged`(item: VersionedItem) throws {
        let left = try Self.mergeTwoVersions(of: item, secondArrivesMidway: false)
        #expect(left.merged == Self.everyMessage)
        #expect(left.waiting == [])
    }

    enum VersionedItem: CaseIterable, Sendable { case package, messageFile }

    private struct Records {
        var merged: [String], waiting: [String]
        var everywhere: [String] { Set(merged + waiting).sorted() }
    }

    private static func mergeTwoVersions(of item: VersionedItem, secondArrivesMidway: Bool) throws -> Records {
        var records = Records(merged: [], waiting: [])
        try Sandbox.with("late-version") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            func with(_ message: String, _ ms: Int64) throws -> Data {
                try ConversationFileWriter.appending(ConvArea.user(message, parent: "m1", ms: F.creationMs + ms, text: message), to: base)
            }
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: with("ours", 10), attachments: [:], to: package)
            let versioned = item == .package ? package : ConversationPackage.jsonlURL(package: package)
            func version(_ name: String, _ jsonl: Data) throws -> DataAreaConflictVersion {
                let kept = try ConversationConflictTests.version(sandbox, name, jsonl: jsonl, attachments: [:])
                guard item == .messageFile else { return kept }
                return DataAreaConflictVersion(id: name, url: ConversationPackage.jsonlURL(package: kept.url), modificationDate: nil, savingComputer: "Device \(name)")
            }
            let first = try version("1", with("theirs1", 20)), second = try version("2", with("theirs2", 30))
            versions.add(first, of: versioned)

            let arrived = OSAllocatedUnfairLock(initialState: false)
            let savedProbe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = savedProbe }
            if secondArrivesMidway {
                // iCloud let the merge write to the package; the merge has not begun.
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == package.lastPathComponent else { return }
                    let isFirst = arrived.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    if isFirst { versions.add(second, of: versioned) }
                }
            } else {
                versions.add(second, of: versioned)
            }
            let isMerged = try ConversationConflicts.resolve(package: package, versions: versions)
            let cameMidway = arrived.withLock { $0 }
            try #require(isMerged && cameMidway == secondArrivesMidway)

            records.merged = try ConvArea.contents(package).lines.compactMap(\.id).sorted()
            records.waiting = try versions.conflictVersions(of: versioned).flatMap { version in
                let file = item == .package ? ConversationPackage.jsonlURL(package: version.url) : version.url
                return try ConversationFileContents.parse(Data(contentsOf: file)).lines.compactMap(\.id)
            }.sorted()
        }
        return records
    }

    // MARK: A Conversation Nobody Has Open

    /// A conversation with the message "ours" here and "theirs" only in a conflict version; what `body` does with it.
    private static func withConflict(
        _ label: String, theirsMs: Int64, _ body: (_ area: any DataArea, _ versions: FakeVersionProvider, _ id: String, _ package: URL) async throws -> Void,
    ) async throws {
        let sandbox = try Sandbox(label)
        defer { sandbox.finish() }
        let versions = FakeVersionProvider()
        let area = try ConvArea.iCloudArea(sandbox, versions: versions, downloads: DataAreaNotes<String>())
        let id = F.newId()
        let base = try F.jsonl(id: id, entries: ["m1"])
        let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m1", ms: F.creationMs + 10, text: "written here"), to: base)
        let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "m1", ms: theirsMs, text: "written elsewhere"), to: base)
        let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: F.creationMs)
        try ConversationPackage.write(jsonl: ours, attachments: [:], to: package)
        try versions.add(ConversationConflictTests.version(sandbox, "theirs", jsonl: theirs, attachments: [:]), of: package)
        try await body(area, versions, id, package)
    }

    @Test
    func `a conversation deleted here stays when another device's later message is only in a conflict version`() async throws {
        let deletedAt = F.creationMs + 1_000_000
        try await Self.withConflict("conflict-delete", theirsMs: deletedAt + 5) { area, _, id, package in
            let root = area.conversationsURL
            _ = try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: root, conversationId: id), deletedAt: deletedAt)
            let result = ConversationDeletion.cleanUp(root: root)
            #expect(result.cameBack == [id] && result.removed.isEmpty, "removed: \(result.removed.map(\.lastPathComponent))")
            #expect(try ConvArea.contents(package).lines.compactMap(\.id).sorted() == ["m1", "ours", "theirs"])
        }
    }

    @Test
    func `a message that is only in a conflict version of a conversation nobody has open is found by the search`() async throws {
        try await Self.withConflict("conflict-closed", theirsMs: F.creationMs + 20) { area, versions, id, package in
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            defer { index.close() }
            let scanner = ConversationIndexTests.FakeScanner(LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL))
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            reconciler.start(initialFullBuild: true)
            // The start, then the first pass, which the start puts on the queue.
            await reconciler.drain()
            await reconciler.drain()
            #expect(try index.searchMessages(matching: "here").map(\.conversationId) == [id], "control: what is here is found")
            #expect(try index.searchMessages(matching: "elsewhere").isEmpty && versions.conflictVersions(of: package).count == 1, "control: nothing is merged before iCloud says so")

            var listing = scanner.scan()
            listing.packages[0].hasUnresolvedConflicts = true
            scanner.push(listing)
            await reconciler.drain()
            #expect(try index.searchMessages(matching: "elsewhere").map(\.conversationId) == [id])
            #expect(versions.conflictVersions(of: package).isEmpty)
            await reconciler.stopAndWaitAsync()
        }
    }

    @Test
    func `iCloud's word that an item has conflict versions reaches the listing of its package`() throws {
        let root = URL(fileURLWithPath: "/fake/FlowDown/Conversations", isDirectory: true)
        let names = ["08-00-00-aaaaaaaa.fdconv", "09-00-00-bbbbbbbb.fdconv"]
        let items = names.flatMap { name -> [UbiquitousMetadataPackageScanner.MetadataItemSnapshot] in
            let package = root.appendingPathComponent("2026-12/2026-12-01/\(name)", isDirectory: true)
            return [
                .init(url: package, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
                .init(
                    url: ConversationPackage.jsonlURL(package: package), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent, fileSize: 10,
                    hasUnresolvedConflicts: name == names[0],
                ),
            ]
        }
        let listed = UbiquitousMetadataPackageScanner.discovery(
            from: items, conversationsURL: root, deletedURL: URL(fileURLWithPath: "/fake/FlowDown/Deleted", isDirectory: true),
        )
        #expect(listed.packages.filter(\.hasUnresolvedConflicts).map(\.packageURL.lastPathComponent) == [names[0]] && listed.packages.count == 2)
    }

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func `a delete in Files spares a conversation whose later message is only in a conflict version`() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let device = try FilesRequestTests.Device("files-conflict")
            do { try await Self.deleteInFiles(device) } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }

        @MainActor
        private static func deleteInFiles(_ device: FilesRequestTests.Device) async throws {
            try await device.launch()
            let item = try device.add(["a"])
            await device.quit()
            try await device.launch()
            await device.quit()
            _ = try device.files().deleteItem(withIdentifier: item.fileId)

            let ms = ConversationTimestamp.milliseconds(of: Date()) + 5000
            let theirs = try ConversationFileWriter.appending(
                ConvArea.user("later", parent: "a", ms: ms, text: "written elsewhere"), to: Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)),
            )
            // Before the data is opened: from then on the delete can be carried out at any moment.
            let versions = FakeVersionProvider()
            try versions.add(ConversationConflictTests.version(device.sandbox, "theirs", jsonl: theirs, attachments: [:]), of: item.url)
            try await device.openData(versions: versions)
            await device.settle()
            #expect(F.exists(item.url), "the conversation was deleted with the message")
            #expect(try device.contents(item).lines.contains { $0.id == "later" })
        }
    #endif

    // MARK: A Version That Is Not Wholly There

    /// Keeps versions that can be removed one by one, as iCloud's can.
    private final class SingleVersions: DataAreaVersionProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [String: [DataAreaConflictVersion]] = [:]
        func add(_ version: DataAreaConflictVersion, of url: URL) { lock.withLock { versions[url.standardizedFileURL.path, default: []].append(version) } }
        func conflictVersions(of url: URL) -> [DataAreaConflictVersion] { lock.withLock { versions[url.standardizedFileURL.path] ?? [] } }
        func removeConflictVersions(of url: URL) throws { lock.withLock { versions[url.standardizedFileURL.path] = nil } }
        func removeConflictVersions(_ merged: [DataAreaConflictVersion], of url: URL) throws {
            lock.withLock { versions[url.standardizedFileURL.path]?.removeAll { merged.contains($0) } }
        }
    }

    @Test(arguments: [true, false])
    func `of two conflict versions only the one that can be read is merged and removed`(isUnreadableFirst: Bool) throws {
        try Sandbox.with("mixed-versions") { sandbox in
            let versions = SingleVersions()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            func with(_ message: String, _ ms: Int64) throws -> Data {
                try ConversationFileWriter.appending(ConvArea.user(message, parent: "m1", ms: F.creationMs + ms, text: message), to: base)
            }
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: with("ours", 10), attachments: [:], to: package)
            let readable = try ConversationConflictTests.version(sandbox, "readable", jsonl: with("theirs1", 20), attachments: [:])
            let unreadable = try ConversationConflictTests.version(sandbox, "unreadable", jsonl: with("theirs2", 30), attachments: [:])
            let messages = ConversationPackage.jsonlURL(package: unreadable.url)
            let away = sandbox.folder.appendingPathComponent("away.jsonl")
            try FileManager.default.moveItem(at: messages, to: away)
            for version in isUnreadableFirst ? [unreadable, readable] : [readable, unreadable] { versions.add(version, of: package) }

            #expect(throws: (any Error).self) { try ConversationConflicts.resolve(package: package, versions: versions) }
            #expect(versions.conflictVersions(of: package).map(\.id) == ["unreadable"])
            #expect(try ConvArea.contents(package).lines.compactMap(\.id).sorted() == ["m1", "ours", "theirs1"])

            try FileManager.default.moveItem(at: away, to: messages)
            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            #expect(versions.conflictVersions(of: package).isEmpty)
            #expect(try ConvArea.contents(package).lines.compactMap(\.id).sorted() == ["m1", "ours", "theirs1", "theirs2"])
        }
    }

    @Test
    func `messages of a conflict version whose message file is not here yet are not thrown away`() throws {
        let after = try Self.resolve { version, _ in
            try FileManager.default.removeItem(at: ConversationPackage.jsonlURL(package: version))
        }
        #expect(after.versionsLeft == ["theirs"], "resolve \(after.outcome), in the conversation: \(after.records ?? [])")
        #expect(after.outcome == .threw)
        #expect(after.records == ["m1", "ours"])
    }

    @Test
    func `a picture of a conflict version that is not downloaded yet is not thrown away`() throws {
        let after = try Self.resolve { version, _ in
            let picture = ConversationPackage.attachmentURL(package: version, fileName: "theirs.png")
            try FileManager.default.removeItem(at: picture)
            try F.placeholder(for: picture)
        }
        #expect(after.versionsLeft == ["theirs"], "resolve \(after.outcome), in the conversation: \(after.records ?? []), pictures: \(after.attachments)")
        #expect(after.outcome == .threw)
        #expect(after.records == ["m1", "ours"])
    }

    @Test
    func `a conversation whose own message file is not downloaded yet is not replaced by the conflict version`() throws {
        let after = try Self.resolve { _, package in
            let jsonl = ConversationPackage.jsonlURL(package: package)
            try FileManager.default.removeItem(at: jsonl)
            try F.placeholder(for: jsonl)
        }
        #expect(after.records == nil, "written in place of the file in iCloud: \(after.records ?? [])")
        #expect(after.versionsLeft == ["theirs"])
        #expect(after.outcome == .threw)
    }

    @Test
    func `control, a conflict version that is wholly there is merged with its message and picture`() throws {
        let after = try Self.resolve { _, _ in }
        #expect(after == After(outcome: .returned(true), versionsLeft: [], records: ["m1", "ours", "theirs"], attachments: ["theirs.png"]))
    }

    private struct After: Equatable {
        enum Outcome: Equatable { case threw, returned(Bool) }
        var outcome: Outcome, versionsLeft: [String]
        /// What the conversation's message file holds; nil when there is none.
        var records: [String]?
        var attachments: [String]
    }

    /// Merges the version "theirs", with one message and one picture, after `change` was made to it or to the package.
    private static func resolve(after change: (_ version: URL, _ package: URL) throws -> Void) throws -> After {
        var after = After(outcome: .threw, versionsLeft: [], records: nil, attachments: [])
        try Sandbox.with("partial-version") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m1", ms: F.creationMs + 10, text: "written here"), to: base)
            let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "m1", ms: F.creationMs + 20, text: "written there"), to: base)
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: ours, attachments: [:], to: package)
            let version = try ConversationConflictTests.version(sandbox, "theirs", jsonl: theirs, attachments: ["theirs.png": Data("theirs".utf8)])
            versions.add(version, of: package)
            try change(version.url, package)

            do { after.outcome = try .returned(ConversationConflicts.resolve(package: package, versions: versions)) } catch {
                print("resolve threw: \(error)")
            }
            after.versionsLeft = versions.conflictVersions(of: package).map(\.id)
            if F.exists(ConversationPackage.jsonlURL(package: package)) {
                after.records = try ConvArea.contents(package).lines.compactMap(\.id).sorted()
            }
            after.attachments = ConversationConflictTests.attachments(package)
        }
        return after
    }
}
