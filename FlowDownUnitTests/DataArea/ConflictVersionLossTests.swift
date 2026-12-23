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
        // Today: "theirs2" is neither in the conversation nor in a version that still waits.
        let left = try Self.mergeTwoVersions(of: .package, secondArrivesMidway: true)
        #expect(left.everywhere == Self.everyMessage, "in the conversation: \(left.merged), in versions still waiting: \(left.waiting)")
    }

    @Test
    func `messages of a second device that arrive while the first conflict of the message file is merged are kept`() throws {
        // Today: the same loss when iCloud keeps the versions of conversation.jsonl instead of the package.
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

    // MARK: A Version That Is Not Wholly There

    @Test
    func `messages of a conflict version whose message file is not here yet are not thrown away`() throws {
        // Today: resolve returns true and removes the version, unread.
        let after = try Self.resolve { version, _ in
            try FileManager.default.removeItem(at: ConversationPackage.jsonlURL(package: version))
        }
        #expect(after.versionsLeft == ["theirs"], "resolve \(after.outcome), in the conversation: \(after.records ?? [])")
        #expect(after.outcome == .threw)
        #expect(after.records == ["m1", "ours"])
    }

    @Test
    func `a picture of a conflict version that is not downloaded yet is not thrown away`() throws {
        // Today: the other device's message is merged without its picture, and the version that had it is removed.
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
        // Today: a message file with only the other device's messages is written beside the placeholder, and the version is removed.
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
