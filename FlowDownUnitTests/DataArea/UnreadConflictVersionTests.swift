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
        let root: URL, id: String, package: URL, versions: SingleVersions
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
    private static func withConversation(oursMs: Int64 = F.creationMs + 10, theirsMs: Int64?, _ body: (Conversation) throws -> Void) throws {
        try Sandbox.with("deleted-conflict") { sandbox in
            let versions = SingleVersions()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            func with(_ message: String, _ ms: Int64) throws -> Data {
                try ConversationFileWriter.appending(ConvArea.user(message, parent: "m1", ms: ms, text: message), to: base)
            }
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: with("ours", oursMs), attachments: [:], to: package)
            let theirs = sandbox.folder.appendingPathComponent("versions/theirs.fdconv", isDirectory: true)
            if let theirsMs {
                try ConversationPackage.write(jsonl: with("theirs", theirsMs), attachments: [:], to: theirs)
                versions.add("theirs", at: theirs, of: package)
            }
            try body(Conversation(
                root: root, id: id, package: package, versions: versions,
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
