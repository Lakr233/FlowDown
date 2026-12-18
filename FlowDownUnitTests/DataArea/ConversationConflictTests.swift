import Foundation
@testable import Storage
import Testing

/// Step 3, commit 3: conflict versions of a conversation's package (`ConversationConflicts`). Two devices that wrote
/// the same package offline: iCloud keeps the other device's copy as a conflict version, of the package or of its jsonl
/// (seen on devices only, mapping 八; both handled). Every version is merged into the current file (step 1's union merge),
/// the attachments the current package lacks copied in first, the result written with a coordinated replace, and the
/// versions removed inside that same coordinated write. Merging again changes nothing. Every test ends with its data
/// area scanned.
@Suite(.serialized, .globalAppState)
struct ConversationConflictTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    /// The other device's copy of the package, as iCloud keeps it (outside the data area).
    static func version(_ sandbox: Sandbox, _ name: String, jsonl: Data, attachments: [String: Data]) throws -> DataAreaConflictVersion {
        let url = sandbox.folder.appendingPathComponent("versions/\(name).fdconv", isDirectory: true)
        try ConversationPackage.write(jsonl: jsonl, attachments: attachments, to: url)
        return DataAreaConflictVersion(id: name, url: url, modificationDate: nil, savingComputer: "Device B")
    }

    static func attachments(_ package: URL) -> [String] {
        let folder = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    @Test
    func `two devices' offline turns are both kept, in one order, with the attachments of both`() throws {
        try Sandbox.with("conflict-package") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m1", ms: F.creationMs + 10, text: "written here"), to: base)
            let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "m1", ms: F.creationMs + 20, text: "written there"), to: base)
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: ours, attachments: ["ours.png": Data("ours".utf8)], to: package)
            let version = try Self.version(sandbox, "1", jsonl: theirs, attachments: ["theirs.png": Data("theirs".utf8), "ours.png": Data("ours".utf8)])
            versions.add(version, of: package)

            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            let merged = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let oursFirst = try ConversationMerge.merge([ours, theirs]).data
            let theirsFirst = try ConversationMerge.merge([theirs, ours]).data
            #expect(merged == oursFirst)
            #expect(merged == theirsFirst, "the same bytes whichever device merges")
            let ids = ConversationFileContents.parse(merged).lines.compactMap(\.id)
            #expect(Set(ids) == ["m1", "ours", "theirs"] && ids.count == 3)
            #expect(Self.attachments(package) == ["ours.png", "theirs.png"])
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: package, fileName: "theirs.png")) == Data("theirs".utf8))
            #expect(versions.conflictVersions(of: package).isEmpty)
            #expect(versions.removedInsideCoordinatedWrites == [true], "removed inside the coordinated write")

            // Nothing left to merge; and the same version seen again (another device's merge brought it) changes nothing.
            #expect(try ConversationConflicts.resolve(package: package, versions: versions) == false)
            versions.add(version, of: package)
            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == merged, "idempotent")
            #expect(Self.attachments(package) == ["ours.png", "theirs.png"])

            // The store reads both turns.
            let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
            #expect(store.tree.entry(id: "ours") != nil && store.tree.entry(id: "theirs") != nil)
            store.close()
        }
    }

    /// A version of the jsonl alone (iCloud may version the file rather than the package): merged the same way.
    @Test
    func `a conflict version of the jsonl is merged too, and an erase on either side wins`() throws {
        try Sandbox.with("conflict-jsonl") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1", "m2"])
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m2", ms: F.creationMs + 10, text: "here"), to: base)
            try ConversationPackage.write(jsonl: ours, attachments: [:], to: package)
            // There, m2 was erased and a turn added.
            var lines = ConversationFileContents.parse(base).lines.map { line in
                line.id == "m2" ? ConversationLine(json: ConversationErasure.erasedJSON(line.json, rev: F.creationMs + 15)) : line
            }
            lines.append(try ConversationLine(encoding: ConvArea.user("theirs", parent: "m2", ms: F.creationMs + 20, text: "there")))
            let theirs = ConversationFileContents(header: ConversationFileContents.parse(base).header, lines: lines)
            let theirsData = try ConversationMerge.merge(contents: [theirs]).data
            let file = sandbox.folder.appendingPathComponent("versions/jsonl-1.jsonl", isDirectory: false)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try theirsData.write(to: file)
            versions.add(DataAreaConflictVersion(id: "j1", url: file, modificationDate: nil, savingComputer: "Device B"), of: ConversationPackage.jsonlURL(package: package))

            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            let merged = try ConvArea.contents(package)
            #expect(Set(merged.lines.compactMap(\.id)) == ["m1", "m2", "ours", "theirs"])
            #expect(merged.lines.first { $0.id == "m2" }?.isErased == true, "erased wins")
            #expect(versions.conflictVersions(of: ConversationPackage.jsonlURL(package: package)).isEmpty)
            #expect(versions.removedInsideCoordinatedWrites == [true])
            let again = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            #expect(try ConversationConflicts.resolve(package: package, versions: versions) == false)
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == again)
        }
    }

    /// A version of another conversation's file is not merged: nothing changes, the versions stay for a later look.
    @Test
    func `a version of another conversation is not merged`() throws {
        try Sandbox.with("conflict-other") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let package = try F.package(id: id, entries: ["m1"], root: root)
            let before = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let version = try Self.version(sandbox, "other", jsonl: F.jsonl(id: F.newId(), entries: ["x1"]), attachments: [:])
            versions.add(version, of: package)
            #expect(throws: (any Error).self) { try ConversationConflicts.resolve(package: package, versions: versions) }
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == before)
            #expect(versions.conflictVersions(of: package).count == 1)
        }
    }
}
