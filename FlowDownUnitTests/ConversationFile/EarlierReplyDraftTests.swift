import Combine
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// A reply only this device's draft holds, as the disk was full, when its conversation is opened again and goes on.
@Suite(.serialized, .globalAppState)
struct EarlierReplyDraftTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Kept = ReplyKeptTests
    typealias F = DataAreaFixtures

    /// Lets nothing be written into a package while `body` runs, as a full disk does.
    static func withFullDisk<Result>(for package: URL, isolation _: isolated (any Actor)? = #isolation, _ body: () async throws -> Result) async throws -> Result {
        try setWritable(false, package: package)
        do {
            let result = try await body()
            try setWritable(true, package: package)
            return result
        } catch {
            try? setWritable(true, package: package)
            throw error
        }
    }

    static func setWritable(_ isWritable: Bool, package: URL) throws {
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: isWritable ? 0o644 : 0o444], ofItemAtPath: ConversationPackage.jsonlURL(package: package).path)
        try manager.setAttributes([.posixPermissions: isWritable ? 0o755 : 0o555], ofItemAtPath: package.path)
    }

    /// What is kept beside the file of a conversation, wherever that is.
    static func drafts(of conversationId: String, root: URL) -> [URL] {
        let folder = FDConvStore.localStateFolder(forRoot: root).appendingPathComponent(FDConvStore.replyDraftsFolderName, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix(conversationId.lowercased()) }
    }

    @MainActor
    static func notices(_ h: S.Harness) -> [String] { h.session.messages.compactMap { ReplyErrorDocument.description(in: $0.document) } }

    /// The conversation is opened again while the disk is still full, and the next message sent once it is not.
    @Test @MainActor
    func `a reply kept on a full disk is shown when the conversation is opened again, and written before the next message`() async throws {
        try await S.run(script: Script([.stream(Script.text("The answer.")), .stream(Script.text("Yes."))])) { h in
            try await Kept.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Tell me.")
                try await Kept.quiet(h.store)
                #expect(h.records == ["user Tell me.", "assistant stop The answer."] && Self.notices(h).count == 1, "\(h.rows)")
                faults.stop()

                let root = h.store.root
                try await Self.withFullDisk(for: h.store.packageURL) {
                    await h.reopen()
                    try await Kept.quiet(h.store)
                    #expect(h.rows.contains("assistant The answer."), "opened again: \(h.rows)")
                    #expect(Self.notices(h).count == 1, "opened again: \(h.rows)")
                }

                try await h.sendAndWait("Still there?")
                try await Kept.quiet(h.store)
                #expect(Self.notices(h).isEmpty, "\(h.rows)")
                await h.reopen()
                let rows = ["user Tell me.", "assistant The answer.", "user Still there?", "assistant Yes."]
                #expect(h.rows == rows, "\(h.rows)")
                #expect(Self.drafts(of: h.conversation.id, root: root).isEmpty)
            }
        }
    }

    /// The disk stays full: the reply that comes next has to be kept beside the file as well.
    @Test @MainActor
    func `a reply kept on a full disk stays when the next one cannot be written either`() async throws {
        try await S.run(script: Script([.stream(Script.text("First answer.")), .stream(Script.text("Second answer."))])) { h in
            try await Kept.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Tell me.")
                try await Kept.quiet(h.store)
                let root = h.store.root

                try await Self.withFullDisk(for: h.store.packageURL) {
                    await h.reopen()
                    h.session.retry(byClearAfter: try #require(h.session.messages.last).objectId)
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil && h.rows.contains("assistant Second answer.") }
                    try await Kept.quiet(h.store)
                    // Opened once more on the full disk, and left.
                    await h.reopen()
                    try await Kept.quiet(h.store)
                }

                faults.stop()
                await h.reopen()
                #expect(h.rows == ["user Tell me.", "assistant Second answer."], "opened again: \(h.rows)")
                let versions = h.session.messages.flatMap { h.session.previousVersions(of: $0) }.map(\.document)
                #expect(versions == ["First answer."], "opened again: \(versions)")
                #expect(Self.drafts(of: h.conversation.id, root: root).isEmpty)
            }
        }
    }

    enum Earlier: String, CaseIterable, Sendable {
        /// Nothing of the reply is in the file.
        case whole
        /// The file has its half, written as the app went to the background.
        case half
        /// The conversation was closed without the app being quit: the draft still counts as one of the running app.
        case sameRun
    }

    private static func reply(_ text: String, ms: Int64) -> PIAssistantMessage {
        PIAssistantMessage(content: [.text(PITextContent(text: text))], api: "", provider: "", model: "", stopReason: "aborted", timestamp: ms)
    }

    /// A conversation with a question, the reply to it in the draft, opened again on a disk that is still full.
    private static func openAgainOnFullDisk(_ earlier: Earlier, id: String, root: URL) throws -> FDConvStore {
        let package = try F.package(id: id, root: root)
        let file = ConversationPackage.jsonlURL(package: package)
        try ConversationFileWriter.appending(ConvArea.user("u1", parent: nil, ms: F.creationMs + 1000, text: "Question"), to: Data(contentsOf: file)).write(to: file)
        let first = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
        if earlier == .half { try first.appendInterruptedReply(reply("The", ms: F.creationMs + 2000), parentId: "u1", id: "half") }
        try first.writeReplyDraft(.init(
            parentId: "u1", id: "whole", interruptedId: earlier == .half ? "half" : nil, reply: reply("The answer", ms: F.creationMs + 2000),
            launchId: earlier == .sameRun ? FDConvStore.launchId : FDConvStore.orphanedLaunchId,
        ))
        first.close()
        try setWritable(false, package: package)
        let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
        _ = try? store.recoverReplyDraft()
        return store
    }

    @Test(arguments: Earlier.allCases)
    func `what the draft held when the conversation was opened again stays while the next reply uses it`(_ earlier: Earlier) async throws {
        try await DataAreaSandbox.withAsync("earlier-draft") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            try await DataAreaQueue.conversation(id).perform {
                let store = try Self.openAgainOnFullDisk(earlier, id: id, root: root)
                // The next reply streams, and is done with the draft.
                try store.writeReplyDraft(.init(parentId: "u1", id: "next", interruptedId: nil, reply: Self.reply("Next", ms: F.creationMs + 9000)))
                store.removeReplyDraft()
                store.close()
                try Self.setWritable(true, package: store.packageURL)

                // The app is opened again: the drafts are those of a process that is gone.
                for url in Self.drafts(of: id, root: root) {
                    var draft = try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: url))
                    #expect(draft.id == "whole", "\(url.lastPathComponent)")
                    draft.launchId = "a process that is gone"
                    try JSONEncoder().encode(draft).write(to: url)
                }
                let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try again.recoverReplyDraft()
                let texts = again.tree.displayItems().compactMap { item -> String? in
                    guard case let .message(.assistant(message)) = item.entry.body else { return nil }
                    return FDConvDisplayRows.texts(message.content)
                }
                #expect(texts == ["The answer"], "opened again: \(texts)")
                #expect(Self.drafts(of: id, root: root).isEmpty)
                again.close()
            }
        }
    }

    @Test
    func `a kept reply that is deleted does not come back`() throws {
        func line(_ id: String) throws -> ConversationLine {
            try ConversationLine(encoding: ConversationEntry(
                id: id, parentId: "u1", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs), body: .message(.assistant(Self.reply(id, ms: F.creationMs))),
            ))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("earlier-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("c.json")
        func kept() throws -> [String] {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .map { try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: $0)).id }.sorted()
        }
        let full = CocoaError(.fileWriteOutOfSpace)
        let earlier = FDConvStore.ReplyDraft(parentId: "u1", id: "first", interruptedId: nil, reply: Self.reply("first", ms: F.creationMs), launchId: FDConvStore.orphanedLaunchId)
        for isAside in [false, true] {
            try JSONEncoder().encode(earlier).write(to: url)
            let unwritten = UnwrittenRecords(conversationId: "c", draftURL: url)
            try unwritten.addRecovered(line("first"), from: url, error: full)
            if isAside {
                try unwritten.add([line("second")], error: full)
                unwritten.keepReply()
            }
            #expect(try kept() == (isAside ? ["first", "second"] : ["first"]))
            #expect(unwritten.erase(["first"], rev: F.creationMs + 1, dropToolCalls: [], keepingDraft: false))
            #expect(try kept() == (isAside ? ["second"] : []))
        }
    }

    @Test
    func `what was kept of a conversation goes when it is deleted`() async throws {
        try await DataAreaSandbox.withAsync("earlier-draft-deleted") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId(), other = F.newId()
            try await DataAreaQueue.conversation(id).perform {
                let store = try Self.openAgainOnFullDisk(.sameRun, id: id, root: root)
                try store.writeReplyDraft(.init(parentId: "u1", id: "next", interruptedId: nil, reply: Self.reply("Next", ms: F.creationMs + 9000)))
                store.close()
                try Self.setWritable(true, package: store.packageURL)
                let beside = store.replyDraftURL.deletingLastPathComponent().appendingPathComponent("\(other).json")
                try Data("{}".utf8).write(to: beside)
                try ConversationDeletion.delete(conversationId: id, package: store.packageURL, root: root, deletedAt: F.creationMs + 99000)
                #expect(Self.drafts(of: id, root: root).isEmpty)
                #expect(FileManager.default.fileExists(atPath: beside.path), "another conversation's stays")
            }
        }
    }

    /// Another device's marker is here, and the launch removes the package. A second copy of the conversation may have gone on.
    @Test(arguments: [false, true])
    func `what was kept of a conversation goes when another device deleted it`(hasSecondCopy: Bool) async throws {
        try await DataAreaSandbox.withAsync("earlier-draft-deleted-elsewhere") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId(), other = F.newId()
            let day: Int64 = 86_400_000
            let package = try F.package(id: id, entries: ["m1"], root: root)
            if hasSecondCopy { try F.package(id: id, entries: ["m1"], root: root, creationMs: F.creationMs + 3 * day) }
            let folder = FDConvStore.localStateFolder(forRoot: root).appendingPathComponent(FDConvStore.replyDraftsFolderName, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in [id, "\(id).\(F.newId())", other] { try Data("{}".utf8).write(to: folder.appendingPathComponent("\(name).json")) }

            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: root, conversationId: id), deletedAt: F.creationMs + day)
            let result = ConversationDeletion.cleanUp(root: root)
            #expect(result.removed.map(\.lastPathComponent) == [package.lastPathComponent] && result.cameBack == (hasSecondCopy ? [id] : []))
            #expect(Self.drafts(of: id, root: root).count == (hasSecondCopy ? 2 : 0))
            #expect(Self.drafts(of: other, root: root).count == 1, "another conversation's stays")
        }
    }

    // MARK: A Half That Is Deleted

    private static func texts(_ store: FDConvStore) -> [String] {
        store.tree.displayItems().compactMap { item in
            guard case let .message(.assistant(message)) = item.entry.body else { return nil }
            return FDConvDisplayRows.texts(message.content)
        }
    }

    private static func heldReplies(of id: String, root: URL) throws -> [String] {
        try drafts(of: id, root: root).map { try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: $0)).id }.sorted()
    }

    /// The disk was full when the conversation was opened again, so only the half shows. It is deleted once there is room,
    /// before or after the next reply took the draft.
    @Test(arguments: [false, true])
    func `a reply does not come back from its draft once its half is deleted`(isAside: Bool) async throws {
        try await DataAreaSandbox.withAsync("deleted-half") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            try await DataAreaQueue.conversation(id).perform {
                let store = try Self.openAgainOnFullDisk(.half, id: id, root: root)
                try Self.setWritable(true, package: store.packageURL)
                try store.append(.init(id: "u2", parentId: "half", body: .message(.user(PIUserMessage(content: .text("More"), timestamp: F.creationMs + 5000)))))
                let next = FDConvStore.ReplyDraft(parentId: "u2", id: "next", interruptedId: nil, reply: Self.reply("Next", ms: F.creationMs + 9000))
                if isAside { try store.writeReplyDraft(next) }
                let held = isAside ? ["next", "whole"] : ["whole"]
                try store.erase(deleting: ["u2"])
                #expect(try Self.heldReplies(of: id, root: root) == held, "control: another message was deleted")

                try store.erase(deleting: ["half"])
                #expect(try Self.heldReplies(of: id, root: root) == held.filter { $0 != "whole" })
                if !isAside { try store.writeReplyDraft(next) }
                store.removeReplyDraft()
                store.close()

                let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try again.recoverReplyDraft()
                #expect(Self.texts(again).isEmpty, "opened again: \(Self.texts(again))")
                again.close()
            }
        }
    }

    /// The same on screen, where the file is written behind the main thread.
    @Test @MainActor
    func `a half reply deleted on screen stays deleted after the next message`() async throws {
        try await FDConvStreamingTests.withDraftOnEveryUpdate {
            try await S.run(script: Script([.stream(Script.text("Hi.")), .stream(Script.text("Yes."))])) { h in
                try await h.sendAndWait("Hello.")
                try await Kept.quiet(h.store)
                let root = h.store.root, id = h.conversation.id
                let last = try #require(h.session.messages.last).objectId
                let now = ConversationTimestamp.milliseconds(of: Date())
                try h.store.append(.init(id: "u2", parentId: last, body: .message(.user(PIUserMessage(content: .text("Tell me."), timestamp: now)))))
                try h.store.appendInterruptedReply(Self.reply("The", ms: now), parentId: "u2", id: "half")
                try h.store.writeReplyDraft(.init(
                    parentId: "u2", id: "whole", interruptedId: "half", reply: Self.reply("The answer", ms: now), launchId: FDConvStore.orphanedLaunchId,
                ))
                try await Kept.quiet(h.store)
                try await Self.withFullDisk(for: h.store.packageURL) {
                    await h.reopen()
                    try await Kept.quiet(h.store)
                }
                let half = try #require(h.session.messages.first { $0.document == "The" }, "\(h.rows)")
                #expect(Self.drafts(of: id, root: root).count == 1)

                h.session.delete(messageIdentifier: half.objectId)
                try await Kept.quiet(h.store)
                try await h.sendAndWait("Still there?")
                try await Kept.quiet(h.store)
                await h.reopen()
                #expect(h.rows.contains("assistant Yes.") && !h.rows.contains { $0.hasPrefix("assistant The") }, "opened again: \(h.rows)")
                // It would come back beside the next message, which the rows do not show.
                let records = try ConvArea.contents(h.store.packageURL).lines.filter { !$0.isErased }.compactMap(\.id)
                #expect(records.contains("u2") && !records.contains("whole") && !records.contains("half"), "\(records)")
                #expect(Self.drafts(of: id, root: root).isEmpty)
            }
        }
    }

    /// The app is killed once the half was erased and before the whole reply is written in its place.
    @Test
    func `control, a reply whose half was erased to be replaced comes back from its draft`() async throws {
        try await DataAreaSandbox.withAsync("replaced-half") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let file = try ConversationPackage.jsonlURL(package: F.package(id: id, root: root))
            try ConversationFileWriter.appending(ConvArea.user("u1", parent: nil, ms: F.creationMs + 1000, text: "Question"), to: Data(contentsOf: file)).write(to: file)
            try await DataAreaQueue.conversation(id).perform {
                let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                let draftURL = store.replyDraftURL
                let answer = Self.reply("The answer", ms: F.creationMs + 2000)
                try store.appendInterruptedReply(Self.reply("The", ms: F.creationMs + 2000), parentId: "u1", id: "half")
                try store.writeReplyDraft(.init(parentId: "u1", id: "whole", interruptedId: "half", reply: answer, launchId: "a process that is gone"))

                let killed = DataAreaNotes<[Data]>()
                let probe = DataAreaFiles.accessProbe
                defer { DataAreaFiles.accessProbe = probe }
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == file.lastPathComponent, let data = try? Data(contentsOf: file) else { return }
                    let lines = ConversationFileContents.parse(data).lines
                    guard lines.contains(where: { $0.id == "half" && $0.isErased }), !lines.contains(where: { $0.id == "whole" }) else { return }
                    killed.add([data, (try? Data(contentsOf: draftURL)) ?? Data()])
                }
                try store.replaceInterruptedReply("half", with: answer, id: "whole")
                DataAreaFiles.accessProbe = probe
                store.close()

                let left = try #require(killed.all.first, "control: the file was written between the two")
                try left[0].write(to: file)
                try left[1].write(to: draftURL)
                let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                #expect(Self.texts(again).isEmpty, "control: the reply is only in the draft")
                try again.recoverReplyDraft()
                #expect(Self.texts(again) == ["The answer"] && Self.drafts(of: id, root: root).isEmpty)
                again.close()
            }
        }
    }

    // MARK: A Draft That Cannot Be Read

    private static func setDraftsReadable(_ isReadable: Bool, of id: String, root: URL) throws {
        for url in drafts(of: id, root: root) {
            try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0o000], ofItemAtPath: url.path)
        }
    }

    @Test(arguments: [false, true])
    func `a draft that cannot be read stays for the next open`(isAside: Bool) async throws {
        try await DataAreaSandbox.withAsync("unread-draft") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let file = try ConversationPackage.jsonlURL(package: F.package(id: id, root: root))
            try ConversationFileWriter.appending(ConvArea.user("u1", parent: nil, ms: F.creationMs + 1000, text: "Question"), to: Data(contentsOf: file)).write(to: file)
            try await DataAreaQueue.conversation(id).perform {
                let first = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                let draft = FDConvStore.ReplyDraft(parentId: "u1", id: "whole", interruptedId: nil, reply: Self.reply("The answer", ms: F.creationMs + 2000), launchId: FDConvStore.orphanedLaunchId)
                try first.writeReplyDraft(draft)
                first.close()
                if isAside { try FileManager.default.moveItem(at: first.replyDraftURL, to: FDConvStore.earlierReplyDraftURL(besides: first.replyDraftURL)) }

                try Self.setDraftsReadable(false, of: id, root: root)
                let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                _ = try? store.recoverReplyDraft()
                #expect(Self.drafts(of: id, root: root).count == 1, "removed without being read")
                // The next reply is done with the draft.
                try store.writeReplyDraft(.init(parentId: "u1", id: "next", interruptedId: nil, reply: Self.reply("Next", ms: F.creationMs + 9000)))
                store.removeReplyDraft()
                store.close()

                try Self.setDraftsReadable(true, of: id, root: root)
                let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try again.recoverReplyDraft()
                #expect(Self.texts(again) == ["The answer"] && Self.drafts(of: id, root: root).isEmpty)
                // What was read and is no draft goes.
                try Data("{".utf8).write(to: isAside ? FDConvStore.earlierReplyDraftURL(besides: again.replyDraftURL) : again.replyDraftURL)
                #expect(try again.recoverReplyDraft() == nil && Self.drafts(of: id, root: root).isEmpty)
                again.close()
            }
        }
    }
}
