import Foundation
@testable import Storage
import Testing

/// Conflict versions that cannot be read (not wholly here yet, say) when a conversation is deleted, or a model, a server
/// or a template is loaded.
@Suite(.serialized, .globalAppState)
struct UnreadConflictVersionTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    /// Keeps versions that can be removed one by one, as iCloud's can.
    private final class SingleVersions: DataAreaVersionProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [String: [DataAreaConflictVersion]] = [:]
        func add(_ id: String, at version: URL, of url: URL) {
            let added = DataAreaConflictVersion(id: id, url: version, modificationDate: nil, savingComputer: "Device B")
            lock.withLock { versions[url.standardizedFileURL.path, default: []].append(added) }
        }

        /// How often the versions were looked for inside a coordinated write.
        private(set) var writes = 0
        func conflictVersions(of url: URL) -> [DataAreaConflictVersion] {
            let isInside = DataAreaFiles.isInsideCoordinatedAccess
            return lock.withLock {
                if isInside { writes += 1 }
                return versions[url.standardizedFileURL.path] ?? []
            }
        }

        func removeConflictVersions(of url: URL) throws { lock.withLock { versions[url.standardizedFileURL.path] = nil } }
        func removeConflictVersions(_ merged: [DataAreaConflictVersion], of url: URL) throws {
            lock.withLock { versions[url.standardizedFileURL.path]?.removeAll { merged.contains($0) } }
        }
    }

    // MARK: A Conversation That Is Deleted

    private static let deletedAt = F.creationMs + 1_000_000

    private struct Conversation {
        let area: any DataArea, root: URL, id: String, package: URL, versions: SingleVersions
        /// The message file of the version, and where it is while it cannot be read.
        let theirs: URL, away: URL

        func delete() throws {
            let list = FDConvStore.pendingDeletionsURL(root: root)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            try FDConvStore.addPendingDeletion(.init(conversationId: id, package: path, marked: true, deletedAt: UnreadConflictVersionTests.deletedAt), in: list)
            try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: UnreadConflictVersionTests.deletedAt)
        }

        var hasMarker: Bool { F.exists(ConversationDeletion.markerURL(root: root, conversationId: id)) }
        var isListed: Bool { !FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)).isEmpty }
        func records() throws -> [String] { try ConvArea.contents(package).lines.compactMap(\.id).sorted() }
    }

    /// A conversation with "ours" here and "theirs" only in a conflict version, or no version when `theirsMs` is nil.
    private static func withConversation(oursMs: Int64 = F.creationMs + 10, theirsMs: Int64?, isTheirsBelowOurs: Bool = false, _ body: (Conversation) throws -> Void) throws {
        try Sandbox.with("deleted-conflict") { sandbox in
            let versions = SingleVersions()
            let area = try ConvArea.area(sandbox, versions: versions)
            let root = area.conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            func with(_ message: String, _ ms: Int64, below parent: String = "m1", in file: Data? = nil) throws -> Data {
                try ConversationFileWriter.appending(ConvArea.user(message, parent: parent, ms: ms, text: message), to: file ?? base)
            }
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: with("ours", oursMs), attachments: [:], to: package)
            let theirs = sandbox.folder.appendingPathComponent("versions/theirs.fdconv", isDirectory: true)
            if let theirsMs {
                let file = try isTheirsBelowOurs ? with("theirs", theirsMs, below: "ours", in: with("ours", oursMs)) : with("theirs", theirsMs)
                try ConversationPackage.write(jsonl: file, attachments: [:], to: theirs)
                versions.add("theirs", at: theirs, of: package)
            }
            try body(Conversation(
                area: area, root: root, id: id, package: package, versions: versions,
                theirs: ConversationPackage.jsonlURL(package: theirs), away: sandbox.folder.appendingPathComponent("away.jsonl"),
            ))
        }
    }

    @Test(arguments: [true, false])
    func `a deleted conversation goes once its conflict version was read, unless that has something newer`(isNewer: Bool) throws {
        try Self.withConversation(theirsMs: Self.deletedAt + (isNewer ? 5 : -5)) { conversation in
            try FileManager.default.moveItem(at: conversation.theirs, to: conversation.away)
            let draft = FDConvStore.localStateFolder(forRoot: conversation.root)
                .appendingPathComponent("\(FDConvStore.replyDraftsFolderName)/\(conversation.id).json", isDirectory: false)
            try FileManager.default.createDirectory(at: draft.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: draft)
            #expect(throws: (any Error).self) { try conversation.delete() }
            #expect(F.exists(conversation.package), "removed with a version nobody has read")
            #expect(conversation.versions.conflictVersions(of: conversation.package).map(\.id) == ["theirs"])
            #expect(conversation.hasMarker && conversation.isListed, "it is deleted all the same")

            // A launch that still cannot read it changes nothing.
            #expect(ConversationDeletion.cleanUp(root: conversation.root).stillListed == [conversation.id])
            #expect(F.exists(conversation.package) && conversation.hasMarker)

            try FileManager.default.moveItem(at: conversation.away, to: conversation.theirs)
            let result = ConversationDeletion.cleanUp(root: conversation.root)
            #expect(result.cameBack == (isNewer ? [conversation.id] : []) && result.removed.count == (isNewer ? 0 : 1))
            #expect(F.exists(conversation.package) == isNewer && conversation.hasMarker == !isNewer && !conversation.isListed)
            #expect(F.exists(draft) == isNewer, "what is kept of a reply stays or goes with the conversation")
            guard isNewer else { return }
            let records = try conversation.records()
            #expect(records == ["m1", "ours", "theirs"])
        }
    }

    @Test
    func `what another device wrote after the delete is kept when only a conflict version has it`() throws {
        try Self.withConversation(theirsMs: Self.deletedAt + 5) { conversation in
            #expect(throws: ConversationDeletion.DeletionError.self) { try conversation.delete() }
            #expect(F.exists(conversation.package) && conversation.isListed)
            #expect(ConversationDeletion.cleanUp(root: conversation.root).cameBack == [conversation.id])
            #expect(!conversation.hasMarker && !conversation.isListed)
            let records = try conversation.records()
            #expect(records == ["m1", "ours", "theirs"])
        }
    }

    /// The last one has a message dated later here, written by a device whose clock is ahead: the person saw it.
    @Test(arguments: [(F.creationMs + 10, Self.deletedAt - 5), (F.creationMs + 10, nil), (Self.deletedAt + 5, Self.deletedAt - 5)] as [(Int64, Int64?)])
    func `control, a delete wins over a conflict version with nothing newer`(oursMs: Int64, theirsMs: Int64?) throws {
        try Self.withConversation(oursMs: oursMs, theirsMs: theirsMs) { conversation in
            try conversation.delete()
            #expect(!F.exists(conversation.package) && conversation.hasMarker && !conversation.isListed)
        }
    }

    /// The list shows the conversation again while the app runs. The person then deletes the newer message, or another version
    /// that cannot be read is there as the app is launched again.
    @Test(arguments: [false, true])
    func `a conversation that came back while the app ran stays at the next launch`(hasUnreadVersion: Bool) throws {
        try Self.withConversation(theirsMs: Self.deletedAt + 5, isTheirsBelowOurs: true) { conversation in
            #expect(throws: ConversationDeletion.DeletionError.wentOnElsewhere(conversation.id)) { try conversation.delete() }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: conversation.area), rootIdentity: conversation.area.identity)
            defer { index.close() }
            let reconciler = ConversationIndexReconciler(area: conversation.area, index: index)
            reconciler.reconcileDisk()
            #expect(try index.entry(id: conversation.id) != nil && !conversation.hasMarker, "control: it is in the list again")

            if hasUnreadVersion {
                try FileManager.default.moveItem(at: conversation.theirs, to: conversation.away)
                conversation.versions.add("unread", at: conversation.theirs.deletingLastPathComponent(), of: conversation.package)
            } else {
                let store = try FDConvStore.open(conversationId: conversation.id, creation: ConvArea.creation(), root: conversation.root)
                try store.erase(deleting: ["theirs"])
                store.close()
                let contents = try ConvArea.contents(conversation.package)
                #expect(!ConversationDeletion.hasRecords(after: Self.deletedAt, in: contents), "control: nothing newer is left")
            }
            let result = ConversationDeletion.cleanUp(root: conversation.root)
            #expect(F.exists(conversation.package) && result.removed.isEmpty, "removed though it was in the list")
            #expect(!conversation.hasMarker && !conversation.isListed, "deleted again by the launch")
            reconciler.reconcileDisk()
            #expect(try index.entry(id: conversation.id) != nil)
        }
    }

    /// Another device's marker is older than what is in the file, and the person deletes the conversation as it comes back.
    @Test
    func `control, a delete made after the marker is not taken back with it`() throws {
        try Self.withConversation(oursMs: Self.deletedAt - 5, theirsMs: nil) { conversation in
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: conversation.root, conversationId: conversation.id), deletedAt: Self.deletedAt - 10)
            let path = try #require(FDConvStore.relativePath(ofPackage: conversation.package, root: conversation.root))
            try FDConvStore.addPendingDeletion(
                .init(conversationId: conversation.id, package: path, marked: true, deletedAt: Self.deletedAt), in: FDConvStore.pendingDeletionsURL(root: conversation.root),
            )
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: conversation.area), rootIdentity: conversation.area.identity)
            defer { index.close() }
            ConversationIndexReconciler(area: conversation.area, index: index).reconcileDisk()
            #expect(!conversation.hasMarker && conversation.isListed)
            // The app was stopped before that delete ran.
            #expect(ConversationDeletion.cleanUp(root: conversation.root).removed.count == 1)
            #expect(!F.exists(conversation.package) && conversation.hasMarker && !conversation.isListed)
        }
    }

    /// The other device has the newer message in its file and takes the marker away. The message reaches the file here before
    /// that is noticed, or after. The person then deletes it.
    @Test(arguments: [true, false])
    func `a conversation that another device brought back stays at the next launch`(isMessageFirst: Bool) throws {
        try Self.withConversation(theirsMs: Self.deletedAt + 5, isTheirsBelowOurs: true) { conversation in
            try FileManager.default.moveItem(at: conversation.theirs, to: conversation.away)
            #expect(throws: (any Error).self) { try conversation.delete() }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: conversation.area), rootIdentity: conversation.area.identity)
            defer { index.close() }
            let reconciler = ConversationIndexReconciler(area: conversation.area, index: index)
            reconciler.reconcileDisk()
            #expect(try index.entry(id: conversation.id) == nil && conversation.hasMarker && conversation.isListed, "control: it is hidden")

            try DataAreaFiles.remove(ConversationDeletion.markerURL(root: conversation.root, conversationId: conversation.id))
            if !isMessageFirst {
                reconciler.reconcileDisk()
                #expect(conversation.isListed, "nothing newer than the delete is here yet")
            }
            try FileManager.default.moveItem(at: conversation.away, to: conversation.theirs)
            #expect(try ConversationConflicts.resolve(package: conversation.package))
            reconciler.reconcileDisk()
            #expect(try index.entry(id: conversation.id) != nil, "control: it is in the list again")
            #expect(!conversation.isListed, "still to be deleted")

            let store = try FDConvStore.open(conversationId: conversation.id, creation: ConvArea.creation(), root: conversation.root)
            try store.erase(deleting: ["theirs"])
            store.close()
            #expect(ConversationDeletion.cleanUp(root: conversation.root).removed.isEmpty)
            #expect(F.exists(conversation.package) && !conversation.hasMarker, "deleted again by the launch")
        }
    }

    /// The file has a message dated later, by a device whose clock is ahead. An earlier delete of the conversation may have
    /// run, and another device brought it back.
    @Test(arguments: [false, true])
    func `control, a delete that has not run yet stays on the list`(hadEarlierDelete: Bool) throws {
        try Self.withConversation(oursMs: Self.deletedAt + 5, theirsMs: hadEarlierDelete ? Self.deletedAt - 5 : nil) { conversation in
            if hadEarlierDelete {
                try FileManager.default.moveItem(at: conversation.theirs, to: conversation.away)
                #expect(throws: (any Error).self) { try conversation.delete() }
                try DataAreaFiles.remove(ConversationDeletion.markerURL(root: conversation.root, conversationId: conversation.id))
                try FileManager.default.moveItem(at: conversation.away, to: conversation.theirs)
            }
            let path = try #require(FDConvStore.relativePath(ofPackage: conversation.package, root: conversation.root))
            try FDConvStore.addPendingDeletion(
                .init(conversationId: conversation.id, package: path, marked: true, deletedAt: Self.deletedAt + 1), in: FDConvStore.pendingDeletionsURL(root: conversation.root),
            )
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: conversation.area), rootIdentity: conversation.area.identity)
            defer { index.close() }
            ConversationIndexReconciler(area: conversation.area, index: index).reconcileDisk()
            #expect(conversation.isListed && !conversation.hasMarker)

            try ConversationDeletion.delete(conversationId: conversation.id, package: conversation.package, root: conversation.root, deletedAt: Self.deletedAt + 1)
            #expect(!F.exists(conversation.package) && conversation.hasMarker && !conversation.isListed)
        }
    }

    // MARK: Models, Servers And Templates

    private static func load<T: SmallFilePayload>(_ versions: [T], _ body: (_ area: any DataArea, _ file: URL, _ provider: SingleVersions, _ version: (Int) -> URL) throws -> Void) throws {
        try Sandbox.with("small-conflict") { sandbox in
            let provider = SingleVersions()
            let area = try ConvArea.area(sandbox, versions: provider)
            let file = T.kind.fileURL(in: area, id: versions[0].fileObjectId)
            try DataAreaFiles.writeSmallFile(versions[0].encode(), to: file)
            func version(_ index: Int) -> URL { sandbox.folder.appendingPathComponent("version-\(index).plist") }
            for index in versions.indices.dropFirst() {
                try versions[index].encode().write(to: version(index))
                provider.add("\(index)", at: version(index), of: file)
            }
            try body(area, file, provider, version)
        }
    }

    private static func setReadable(_ isReadable: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0o000], ofItemAtPath: url.path)
    }

    /// `versions`: the one here, one that can be read, one that cannot, each newer than the one before.
    private static func unreadVersionStays<T: SmallFilePayload>(_ versions: [T]) throws {
        try load(versions) { area, file, provider, version in
            try setReadable(false, version(2))
            #expect(SmallFileStore.loadAll(T.self, in: area).items == [versions[1]])
            #expect(provider.conflictVersions(of: file).map(\.id) == ["2"], "\(T.kind): cleared without being read")

            // Nothing is written while there is nothing new to read: every write tells iCloud and the watcher.
            let writes = provider.writes
            #expect(SmallFileStore.loadAll(T.self, in: area).items == [versions[1]])
            #expect(SmallFileStore.loadOne(T.self, id: versions[0].fileObjectId, in: area) == versions[1])
            #expect(provider.writes == writes)

            try setReadable(true, version(2))
            #expect(SmallFileStore.loadAll(T.self, in: area).items == [versions[2]])
            #expect(provider.conflictVersions(of: file).isEmpty)
            #expect(try DataAreaFiles.read(file) == versions[2].encode())
        }
    }

    /// The one here is the newest, and cannot be read.
    private static func unreadFileStays<T: SmallFilePayload>(_ versions: [T]) throws {
        try load([versions[2], versions[0]]) { area, file, provider, _ in
            try setReadable(false, file)
            defer { try? setReadable(true, file) }
            #expect(SmallFileStore.loadAll(T.self, in: area).unreadableFiles == [file.lastPathComponent])
            #expect(provider.conflictVersions(of: file).count == 1)

            try setReadable(true, file)
            #expect(try DataAreaFiles.read(file) == versions[2].encode(), "\(T.kind): replaced without being read")
            #expect(SmallFileStore.loadAll(T.self, in: area).items == [versions[2]])
            #expect(provider.conflictVersions(of: file).isEmpty)
        }
    }

    private static let date = Date(timeIntervalSince1970: 1_735_000_000)

    @Test
    func `what cannot be read of a model with conflict versions stays`() throws {
        let id = UUID().uuidString
        let versions = (1 ... 3).map {
            CloudModelFile(
                objectId: id, deviceId: "d\($0)", model_identifier: "m\($0)", model_list_endpoint: "", creation: Self.date, modified: Self.date,
                endpoint: "https://a.invalid", modifiedMs: Int64($0) * 1000, hasSecret: false,
            )
        }
        try Self.unreadVersionStays(versions)
        try Self.unreadFileStays(versions)
    }

    @Test
    func `what cannot be read of a server with conflict versions stays`() throws {
        let id = UUID().uuidString
        let versions = (1 ... 3).map {
            MCPServerFile(
                objectId: id, deviceId: "d\($0)", name: "s\($0)", endpoint: "https://a.invalid/mcp", creation: Self.date, modified: Self.date,
                modifiedMs: Int64($0) * 1000, hasSecret: false,
            )
        }
        try Self.unreadVersionStays(versions)
        try Self.unreadFileStays(versions)
    }

    @Test
    func `what cannot be read of a template with conflict versions stays`() throws {
        let id = UUID()
        let versions = (1 ... 3).map {
            ChatTemplateFile(
                id: id, name: "t\($0)", avatar: Data([UInt8($0)]), prompt: "p\($0)", inheritApplicationPrompt: true, deviceId: "d\($0)", sortIndex: 0,
                creation: Self.date, modified: Self.date, modifiedMs: Int64($0) * 1000,
            )
        }
        try Self.unreadVersionStays(versions)
        try Self.unreadFileStays(versions)
    }
}
