@testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// The attachment files of deleted messages (`AttachmentCleanup`): gone at once in local storage, seven days after the
/// delete in iCloud, and never while anything in the conversation still needs them.
@Suite(.serialized, .globalAppState)
struct AttachmentCleanupTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    static let day: Int64 = 24 * 60 * 60 * 1000
    static let hour: Int64 = 60 * 60 * 1000

    /// A conversation in a data area, as one device has it.
    struct Place {
        let area: any DataArea
        let versions: FakeVersionProvider
        let id: String
        let package: URL

        var path: String { DataAreaScan.relativePath(of: package, in: area.conversationsURL) }
        var jsonl: URL { ConversationPackage.jsonlURL(package: package) }
        var files: Set<String> { Set(ConversationConflictTests.attachments(package)) }

        func attachment(_ name: String) -> URL { ConversationPackage.attachmentURL(package: package, fileName: name) }
        func contents() throws -> ConversationFileContents { try ConvArea.contents(package) }

        /// What the index does with a file it reads.
        func index(at ms: Int64 = now()) throws {
            let snapshot = DataAreaPackageSnapshot(relativePath: path, packageURL: package, isDownloaded: true, jsonlSize: 0, jsonlMtimeMs: 0)
            try AttachmentCleanup.note(contents(), of: snapshot, in: area, now: ConvArea.creation(ms))
            try ConvArea.drain(id)
        }

        /// The app is opened, or comes back, at `ms`.
        func look(at ms: Int64) throws {
            AttachmentCleanup.lookAtDue(in: area, now: ConvArea.creation(ms))
            try ConvArea.drain(id)
        }

        func write(_ entries: [ConversationEntry], _ pictures: [Data] = []) throws {
            var file = FileManager.default.fileExists(atPath: jsonl.path) ? try Data(contentsOf: jsonl) : try F.jsonl(id: id, entries: [])
            for entry in entries { file = try ConversationFileWriter.appending(entry, to: file) }
            let files = Dictionary(uniqueKeysWithValues: pictures.map { (AttachmentCleanupTests.name($0), $0) })
            try ConversationPackage.write(jsonl: file, attachments: files, to: package)
        }

        func erase(_ ids: Set<String>, at ms: Int64) throws {
            try ConversationErasure.erase(ids: ids, rev: ms, in: Data(contentsOf: jsonl)).write(to: jsonl)
        }

        var waiting: [AttachmentCleanup.Waiting] { AttachmentCleanup.waiting(root: area.conversationsURL) }
        var firstLook: Int64? { AttachmentCleanup.firstLook(at: path, root: area.conversationsURL) }
    }

    static func now() -> Int64 { ConversationTimestamp.milliseconds(of: Date()) }
    static func picture(_ text: String) -> Data { Data([0x89, 0x50, 0x4E, 0x47]) + Data(text.utf8) }
    static func name(_ data: Data) -> String { ConversationAttachmentFile.fileName(for: data, type: ConversationAttachmentFile.detectType(data)) }

    static func block(_ picture: Data, preview: Data? = nil) -> PIContentBlock {
        .image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(kind: "image", file: name(picture), preview: preview.map(name))))
    }

    static func message(_ id: String, parent: String? = nil, ms: Int64 = 1, _ blocks: [PIContentBlock], versionOf: String? = nil) -> ConversationEntry {
        ConversationEntry(
            id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + ms),
            body: .message(.user(PIUserMessage(content: .blocks([.text(PITextContent(text: "about \(id)"))] + blocks), timestamp: F.creationMs + ms, fd: versionOf.map { MessageFD(versionOf: $0) }))),
        )
    }

    static func reply(_ id: String, _ blocks: [PIContentBlock]) -> PIAssistantMessage {
        PIAssistantMessage(content: [.text(PITextContent(text: "reply \(id)"))] + blocks, api: "openai-completions", provider: "host", model: "m", stopReason: "stop", timestamp: F.creationMs)
    }

    static func withLocal(_ label: String, _ body: (Place) throws -> Void) throws {
        try Sandbox.with(label) { sandbox in
            let versions = FakeVersionProvider()
            let area = try ConvArea.area(sandbox, versions: versions)
            try body(place(in: area, versions: versions))
        }
    }

    /// `isUpToDate` answers for iCloud, which the tests do not have, and `network` for the system.
    static func withICloud(
        _ label: String, isUpToDate: @escaping @Sendable () -> Bool = { true }, network: DownloadNetworkMonitor = network(isOnline: true),
        _ body: (Sandbox, Place) throws -> Void,
    ) throws {
        let previous = (AttachmentCleanup.isUpToDate, AttachmentCleanup.network)
        AttachmentCleanup.isUpToDate = { _ in isUpToDate() }
        AttachmentCleanup.network = network
        defer { (AttachmentCleanup.isUpToDate, AttachmentCleanup.network) = previous }
        try Sandbox.with(label) { sandbox in
            let versions = FakeVersionProvider()
            let area = try ConvArea.iCloudArea(sandbox, versions: versions, downloads: DataAreaNotes<String>())
            try body(sandbox, place(in: area, versions: versions))
        }
    }

    static func place(in area: any DataArea, versions: FakeVersionProvider, id: String = F.newId()) -> Place {
        let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: F.creationMs)
        return Place(area: area, versions: versions, id: id, package: package)
    }

    static let one = picture("one"), two = picture("two"), three = picture("three")

    /// Nil: the system has not answered yet.
    static func network(isOnline: Bool?) -> DownloadNetworkMonitor {
        let network = DownloadNetworkMonitor(isStarted: true)
        if let isOnline { answer(isOnline, on: network) }
        return network
    }

    static func answer(_ isOnline: Bool, on network: DownloadNetworkMonitor) {
        network.take(DownloadNetworkMonitor.PathSnapshot(isSatisfied: isOnline, isExpensiveOrConstrained: false, hasUnmeteredInterface: true))
    }

    /// What is to run later, and in how many seconds.
    typealias Later = DataAreaNotes<(seconds: TimeInterval, run: @Sendable () -> Void)>

    static func withLater(_ body: (Later) throws -> Void) rethrows {
        let later = Later(), previous = AttachmentCleanup.later
        AttachmentCleanup.later = { later.add(($0, $1)) }
        defer { AttachmentCleanup.later = previous }
        try body(later)
    }

    // MARK: Local Storage

    @Test
    func `in local storage the files of a deleted message go at once, with its preview and its document, and only those`() throws {
        try Self.withLocal("cleanup-local") { place in
            let document = Data("a long document".utf8)
            let text = PIContentBlock.text(PITextContent(text: "…", fd: BlockFD(kind: "document", file: Self.name(document))))
            try place.write([
                Self.message("a", [Self.block(Self.one, preview: Self.two), text]), Self.message("b", parent: "a", ms: 2, [Self.block(Self.three)]),
            ], [Self.one, Self.two, Self.three, document])
            try place.index()
            #expect(place.files.count == 4 && place.waiting.isEmpty)

            try place.erase(["a"], at: Self.now())
            try place.index()
            #expect(place.files == [Self.name(Self.three)])
            #expect(place.waiting.isEmpty)
        }
    }

    @Test
    func `a tool's image goes with its result`() throws {
        try Self.withLocal("cleanup-tool") { place in
            let result = PIToolResultMessage(toolCallId: "call", toolName: "draw", content: [Self.block(Self.one)], isError: false, timestamp: F.creationMs)
            try place.write([
                Self.message("a", []),
                ConversationEntry(id: "r", parentId: "a", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 2), body: .message(.toolResult(result))),
            ], [Self.one])
            try place.erase(["r"], at: Self.now())
            try place.index()
            #expect(place.files.isEmpty)
        }
    }

    @Test
    func `a picture that another message, another branch, an edit or the icon still has stays until the last of them is deleted`() throws {
        try Self.withLocal("cleanup-shared") { place in
            try place.write([
                Self.message("a", [Self.block(Self.one), Self.block(Self.two), Self.block(Self.three)]),
                Self.message("branch", [Self.block(Self.one)]),
                ConversationEntry(
                    id: "edit", parentId: "a", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 2),
                    body: .contextEdit(targetId: "a", replacement: ConversationContextReplacement(content: .blocks([Self.block(Self.two)]))),
                ),
                ConversationEntry(
                    id: "icon", parentId: "a", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 3),
                    body: .custom(customType: ConversationFileFormat.CustomType.meta, data: .object(["icon": .string(Self.name(Self.three))])),
                ),
            ], [Self.one, Self.two, Self.three])
            try place.erase(["a"], at: Self.now())
            try place.index()
            #expect(place.files == Set([Self.one, Self.two, Self.three].map(Self.name)))

            try place.erase(["branch", "edit"], at: Self.now())
            try place.index()
            #expect(place.files == [Self.name(Self.three)])
        }
    }

    @Test
    func `a retried message keeps its picture when the first one is deleted`() throws {
        try Self.withLocal("cleanup-retry") { place in
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: place.area.conversationsURL)
            try store.append(FDConvStore.Record(id: "again", parentId: nil, body: Self.message("again", [Self.block(Self.one)]).body))
            try store.erase(["a"])
            store.close()
            try place.index()
            #expect(place.files == [Self.name(Self.one)])
        }
    }

    @Test
    func `what a draft holds, the current one or one put aside, keeps its pictures`() throws {
        try Self.withLocal("cleanup-draft") { place in
            try place.write([Self.message("a", [Self.block(Self.one), Self.block(Self.two), Self.block(Self.three)])], [Self.one, Self.two, Self.three])
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: place.area.conversationsURL)
            try store.writeReplyDraft(FDConvStore.ReplyDraft(parentId: "a", id: "d1", interruptedId: nil, reply: Self.reply("d1", [Self.block(Self.one)])))
            try FileManager.default.moveItem(at: store.replyDraftURL, to: FDConvStore.earlierReplyDraftURL(besides: store.replyDraftURL))
            try store.writeReplyDraft(FDConvStore.ReplyDraft(parentId: "a", id: "d2", interruptedId: nil, reply: Self.reply("d2", [Self.block(Self.two)])))
            try place.erase(["a"], at: Self.now())
            try place.index()
            #expect(place.files == [Self.name(Self.one), Self.name(Self.two)])
            #expect(place.waiting.count == 1, "the draft may come to nothing")

            FDConvStore.removeReplyDrafts(conversationId: place.id, root: place.area.conversationsURL)
            try place.index()
            #expect(place.files.isEmpty)
        }
    }

    @Test
    func `a picture that was just stored stays until the message with it is written and deleted`() throws {
        try Self.withLocal("cleanup-stored") { place in
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            let clock = ConvArea.Clock(Self.now())
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: place.area.conversationsURL, now: { clock.date })
            _ = try store.storeAttachment(Self.one, type: ConversationAttachmentFile.detectType(Self.one))
            try store.erase(["a"])
            try place.index()
            #expect(place.files == [Self.name(Self.one)], "its message is on the way")
            #expect(place.waiting.count == 1, "it may never be written")

            clock.set(Self.now() + 1000)
            try store.append(FDConvStore.Record(id: "b", parentId: nil, body: Self.message("b", [Self.block(Self.one)]).body))
            try store.erase(["b"])
            store.close()
            try place.index(at: Self.now() + 2000)
            #expect(place.files.isEmpty)
        }
    }

    @Test
    func `a picture that was just stored stays also when the conversation has messages from a clock that was ahead`() throws {
        try Self.withLocal("cleanup-ahead") { place in
            try place.write([Self.message("a", ms: Self.now() - F.creationMs + Self.day, [Self.block(Self.one)])], [Self.one])
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: place.area.conversationsURL)
            try store.erase(["a"])
            _ = try store.storeAttachment(Self.one, type: ConversationAttachmentFile.detectType(Self.one))
            try place.index()
            #expect(place.files == [Self.name(Self.one)], "its message is on the way")

            try store.append(FDConvStore.Record(id: "b", parentId: nil, body: Self.message("b", [Self.block(Self.one)]).body))
            try store.erase(["b"])
            store.close()
            try place.index(at: Self.now() + 2 * Self.day)
            #expect(place.files.isEmpty)
        }
    }

    @Test
    func `in local storage a copy from before does not bring the picture back`() throws {
        try Self.withLocal("cleanup-old-copy") { place in
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])], [Self.one, Self.two])
            let old = place.package.deletingLastPathComponent().appendingPathComponent("old", isDirectory: true)
            try FileManager.default.copyItem(at: place.package, to: old)
            try place.erase(["a"], at: Self.now())
            try place.index()
            #expect(place.files == [Self.name(Self.two)])

            let read = try ConversationPackage.read(package: old)
            try ConversationPackage.write(jsonl: read.jsonl, attachments: read.attachments, to: place.package)
            #expect(place.files == [Self.name(Self.two)], "written again")
            try FilesConversationChange.merge(old, into: place.package)
            #expect(place.files == [Self.name(Self.two)], "edited in the Files app")
        }
    }

    @Test
    func `what cannot be read, or is not here, keeps every file, and the look is taken again later`() throws {
        try Self.withLocal("cleanup-doubt") { place in
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])], [Self.one, Self.two])
            try place.erase(["a"], at: Self.now())
            let whole = try Data(contentsOf: place.jsonl)

            // Only the index knows of it yet: the file is damaged, or the other picture is not here, as it is looked at.
            let entry = AttachmentCleanup.Waiting(package: place.path, conversationId: place.id, due: 0)
            let list = AttachmentCleanup.fileURL(root: place.area.conversationsURL)
            try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
            func look() throws -> Bool {
                try JSONEncoder().encode([entry]).write(to: list)
                try place.look(at: Self.now())
                return place.files.contains(Self.name(Self.one)) && place.waiting == [entry]
            }
            try (whole + Data("{\"type\":\"mess\n".utf8)).write(to: place.jsonl)
            #expect(try look(), "a line that cannot be read")
            try whole.write(to: place.jsonl)

            try FileManager.default.removeItem(at: place.attachment(Self.name(Self.two)))
            let placeholder = try F.placeholder(for: place.attachment(Self.name(Self.two)))
            #expect(try look(), "a file that is not downloaded")
            try FileManager.default.removeItem(at: placeholder)

            let kept = place.package.appendingPathComponent("conversation.damaged.jsonl")
            try Data("damaged".utf8).write(to: kept)
            #expect(try look(), "a damaged file kept beside it")
            try FileManager.default.removeItem(at: kept)

            #expect(try !look(), "control: goes once everything is here")
            #expect(place.files.isEmpty && place.waiting.isEmpty)
        }
    }

    @Test
    func `nothing is removed from a data area that is read only`() throws {
        try Sandbox.with("cleanup-read-only") { sandbox in
            let area = try ConvArea.area(sandbox)
            area.access = .readOnly(formatVersion: 99)
            let place = Self.place(in: area, versions: FakeVersionProvider())
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: Self.now())
            let before = Sandbox.snapshot(of: area.rootURL)
            try place.index()
            #expect(Sandbox.snapshot(of: area.rootURL) == before)
        }
    }

    @Test
    func `the list of where to look can be lost`() throws {
        try Self.withICloud("cleanup-list") { _, place in
            let start = Self.now()
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: start - 8 * Self.day)
            try place.index(at: start)
            #expect(place.waiting.count == 1)
            try Data("not a list".utf8).write(to: AttachmentCleanup.fileURL(root: place.area.conversationsURL))
            try place.index(at: start + Self.hour)
            #expect(place.files.isEmpty)
        }
    }

    // MARK: iCloud

    @Test
    func `in iCloud the files stay seven days from the last delete, on every device`() throws {
        try Self.withICloud("cleanup-days") { sandbox, place in
            let deleted = Self.now() - Self.day
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: deleted - 3 * Self.day)
            try place.erase(["b"], at: deleted)
            try place.index(at: deleted)
            for ms in [deleted + 4 * Self.day, deleted + 7 * Self.day - 1] {
                try place.look(at: ms)
                #expect(place.files.count == 1)
            }

            // Another device, which never saw the delete, gets the file weeks later.
            let versions = FakeVersionProvider()
            let there = ICloudDataArea(
                rootURL: sandbox.folder.appendingPathComponent("other/FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: Sandbox.tokenB),
                versions: versions, download: { _ in },
            )
            sandbox.register(there)
            DataAreaRegistry.registerLocalState(sandbox.folder.appendingPathComponent("other/Local", isDirectory: true), forConversationsRoot: there.conversationsURL)
            let other = Self.place(in: there, versions: versions, id: place.id)
            try FileManager.default.createDirectory(at: other.package.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: place.package, to: other.package)

            for (device, ms) in [(place, deleted + 7 * Self.day), (other, deleted + 20 * Self.day)] {
                try device.index(at: ms)
                #expect(device.files.count == 1, "it may have missed something until now")
                try device.look(at: ms + 60000)
                #expect(device.files.count == 1)
                try device.look(at: ms + Self.hour)
                #expect(device.files.isEmpty && device.waiting.isEmpty)
            }
        }
    }

    @Test
    func `a message from another device that names the picture within the seven days keeps it`() throws {
        try Self.withICloud("cleanup-cancelled") { sandbox, place in
            let deleted = Self.now() - 8 * Self.day
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            let theirs = try ConversationFileWriter.appending(Self.message("theirs", ms: 5, [Self.block(Self.one)]), to: Data(contentsOf: place.jsonl))
            try place.erase(["a"], at: deleted)
            try place.index(at: deleted + 7 * Self.day)

            let version = try ConversationConflictTests.version(sandbox, "1", jsonl: theirs, attachments: [Self.name(Self.one): Self.one])
            place.versions.add(DataAreaConflictVersion(id: "1", url: ConversationPackage.jsonlURL(package: version.url), modificationDate: nil, savingComputer: nil), of: place.jsonl)
            try place.look(at: deleted + 7 * Self.day + Self.hour)
            #expect(place.files.count == 1)
            #expect(try place.contents().lines.compactMap(\.id).sorted() == ["a", "theirs"], "the other device's version was merged first")
            #expect(place.waiting.isEmpty)
        }
    }

    @Test
    func `a version that cannot be merged yet, or a file iCloud has something newer of, keeps the picture`() throws {
        let isUpToDate = OSAllocatedUnfairLock(initialState: false)
        try Self.withICloud("cleanup-not-synced", isUpToDate: { isUpToDate.withLock { $0 } }) { sandbox, place in
            let start = Self.now()
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: start - 8 * Self.day)
            for step in 0 ..< 4 { try place.index(at: start + Int64(step) * Self.hour) }
            #expect(place.files.count == 1 && place.waiting.count == 1, "not up to date")

            isUpToDate.withLock { $0 = true }
            let version = DataAreaConflictVersion(id: "1", url: sandbox.folder.appendingPathComponent("not-here.fdconv", isDirectory: true), modificationDate: nil, savingComputer: nil)
            place.versions.add(version, of: place.package)
            for step in 5 ..< 9 { try place.index(at: start + Int64(step) * Self.hour) }
            #expect(place.files.count == 1 && place.waiting.count == 1, "a version that cannot be read")

            try place.versions.removeConflictVersions(of: place.package)
            for step in 10 ..< 12 { try place.look(at: start + Int64(step) * Self.hour) }
            #expect(place.files.isEmpty, "control")
        }
    }

    @Test(arguments: ["offline meanwhile", "in the background meanwhile", "closed meanwhile", "asleep meanwhile"])
    func `the second look confirms the first only while the app was online in between`(what: String) throws {
        let network = Self.network(isOnline: true)
        try Self.withICloud("cleanup-connection", network: network) { _, place in
            let start = Self.now()
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: start - 8 * Self.day)
            try place.index(at: start)
            var second = start + Self.hour
            switch what {
            case "offline meanwhile":
                Self.answer(false, on: network)
                Self.answer(true, on: network)
            case "in the background meanwhile": AttachmentCleanup.appWasAway()
            case "closed meanwhile": AttachmentCleanup.network = Self.network(isOnline: true)
            // Nobody tells a sleeping app that the network was gone.
            default: second = start + Self.day
            }
            try place.look(at: second)
            #expect(place.files.count == 1, "it has not heard yet what other devices did meanwhile")
            try place.look(at: second + Self.hour)
            #expect(place.files.isEmpty && place.waiting.isEmpty)
        }
    }

    @Test
    func `a first look during which the network went away does not count for the connection after it`() throws {
        let network = Self.network(isOnline: true), drops = OSAllocatedUnfairLock(initialState: false)
        try Self.withICloud("cleanup-dropped", isUpToDate: {
            // Right after it was asked whether the app is online.
            if drops.withLock({ $0 }) {
                Self.answer(false, on: network)
                Self.answer(true, on: network)
            }
            return true
        }, network: network) { _, place in
            let start = Self.now()
            try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
            try place.erase(["a"], at: start - 8 * Self.day)
            drops.withLock { $0 = true }
            try place.index(at: start)
            drops.withLock { $0 = false }
            try place.look(at: start + Self.hour)
            #expect(place.files.count == 1, "it has not heard yet what other devices did meanwhile")
            try place.look(at: start + 2 * Self.hour)
            #expect(place.files.isEmpty && place.waiting.isEmpty)
        }
    }

    @Test @MainActor
    func `the app going to the background, and coming back, begins a new connection`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let previous = AttachmentCleanup.network, network = Self.network(isOnline: true)
        AttachmentCleanup.network = network
        defer { AttachmentCleanup.network = previous }
        _ = ConversationManager.shared
        let center = NotificationCenter.default, before = network.connection
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let away = network.connection
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let back = network.connection
        #expect(before != away && away != back)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(network.connection == back, "it was not away")
    }

    // MARK: At Launch

    @Test
    func `at launch it looks once there is a network, and once more eleven minutes later`() throws {
        let network = Self.network(isOnline: nil), clock = ConvArea.Clock(Self.now())
        try Self.withLater { later in
            try Self.withICloud("cleanup-launch", network: network) { _, place in
                let start = Self.now()
                try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
                try place.erase(["a"], at: start - 8 * Self.day)
                try place.index(at: start)
                AttachmentCleanup.lookAndConfirm(in: place.area, now: { clock.date })
                try ConvArea.drain(place.id)
                #expect(place.waiting.count == 1 && place.firstLook == nil, "nothing is known of iCloud yet")

                Self.answer(false, on: network)
                try ConvArea.drain(place.id)
                #expect(place.waiting.count == 1 && place.firstLook == nil && later.all.isEmpty)

                Self.answer(true, on: network)
                try ConvArea.drain(place.id)
                #expect(place.firstLook == ConversationTimestamp.milliseconds(of: clock.date))
                #expect(place.files.count == 1 && later.all.map(\.seconds) == [11 * 60])

                clock.set(start + 11 * 60 * 1000)
                later.all.first?.run()
                try ConvArea.drain(place.id)
                #expect(place.files.isEmpty && place.waiting.isEmpty)
                Self.answer(false, on: network)
                Self.answer(true, on: network)
                #expect(later.all.count == 1, "only at launch")
            }
        }
    }

    @Test
    func `back from the background it looks anew, and once more eleven minutes after that, not before`() throws {
        let clock = ConvArea.Clock(Self.now())
        try Self.withLater { later in
            try Self.withICloud("cleanup-back") { _, place in
                let start = Self.now(), minute: Int64 = 60 * 1000
                try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
                try place.erase(["a"], at: start - 8 * Self.day)
                try place.index(at: start)
                func at(_ minutes: Int64, _ look: () -> Void) throws {
                    clock.set(start + minutes * minute)
                    look()
                    try ConvArea.drain(place.id)
                }
                try at(0) { AttachmentCleanup.lookAndConfirm(in: place.area, now: { clock.date }) }
                AttachmentCleanup.appWasAway()
                try at(11) { later.all[0].run() }
                #expect(place.files.count == 1 && place.firstLook == nil, "in the background, where it may sleep right after")

                AttachmentCleanup.appWasAway()
                try at(12) { AttachmentCleanup.lookAndConfirm(in: place.area, now: { clock.date }) }
                try at(22) { later.all[0].run() }
                #expect(place.files.count == 1 && later.all.map(\.seconds) == [660, 660])
                try at(23) { later.all[1].run() }
                #expect(place.files.isEmpty && place.waiting.isEmpty)
            }
        }
    }

    @Test
    func `someone who comes every third day gets rid of them in one longer visit`() throws {
        let clock = ConvArea.Clock(0)
        try Self.withLater { later in
            try Self.withICloud("cleanup-seldom") { _, place in
                let start = Self.now()
                try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
                try place.erase(["a"], at: start - 8 * Self.day)
                try place.index(at: start)
                for days in [Int64(3), 6] {
                    clock.set(start + days * Self.day)
                    AttachmentCleanup.lookAndConfirm(in: place.area, now: { clock.date })
                    try ConvArea.drain(place.id)
                }
                #expect(place.files.count == 1)
                clock.set(start + 6 * Self.day + 11 * 60 * 1000)
                later.all.last?.run()
                try ConvArea.drain(place.id)
                #expect(place.files.isEmpty)
            }
        }
    }

    @Test
    func `at launch nothing is to run later while nothing is due, nor for a data area the app has left`() throws {
        let network = Self.network(isOnline: nil)
        try Self.withLater { later in
            try Self.withICloud("cleanup-idle", network: network) { _, place in
                let start = Self.now()
                try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
                AttachmentCleanup.lookAndConfirm(in: place.area)
                try place.erase(["a"], at: start)
                try place.index(at: start)
                #expect(place.waiting.count == 1)
                AttachmentCleanup.lookAndConfirm(in: place.area)

                AttachmentCleanup.lookAndConfirm(in: place.area, now: { ConvArea.creation(start + 8 * Self.day) })
                DataAreaRegistry.unregister(place.area)
                Self.answer(true, on: network)
                try ConvArea.drain(place.id)
                #expect(later.all.isEmpty && place.waiting.count == 1 && place.firstLook == nil)
            }
        }
    }

    @Test
    func `the log says at launch how many conversations wait, and why a look did not count`() throws {
        let network = Self.network(isOnline: nil), isUpToDate = OSAllocatedUnfairLock(initialState: false)
        try Self.withLater { _ in
            try Self.withICloud("cleanup-log", isUpToDate: { isUpToDate.withLock { $0 } }, network: network) { _, place in
                let start = Self.now(), log = SyncLogTests.Log()
                AttachmentCleanup.lookAndConfirm(in: place.area)
                let fresh = Self.place(in: place.area, versions: place.versions)
                for (place, days) in [(place, Int64(8)), (fresh, 1)] {
                    try place.write([Self.message("a", [Self.block(Self.one)])], [Self.one])
                    try place.erase(["a"], at: start - days * Self.day)
                    try place.index(at: start)
                }
                AttachmentCleanup.lookAndConfirm(in: place.area)
                Self.answer(false, on: network)
                Self.answer(true, on: network)
                try ConvArea.drain(place.id)
                isUpToDate.withLock { $0 = true }
                AttachmentCleanup.lookAndConfirm(in: place.area)
                try ConvArea.drain(place.id)
                #expect(log.sync.filter { $0.hasPrefix("attachments ") } == [
                    "attachments waiting=2 due=1 counted=0 reason=offline",
                    "attachments waiting=2 due=1 counted=0 reason=not-up-to-date",
                    "attachments waiting=2 due=1 counted=1 reason=none",
                ])
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `the system is asked for the network by the first that needs it`() async {
        let network = DownloadNetworkMonitor()
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        network.whenOnline({ answer.yield() }, offline: { answer.yield() })
        for await _ in answers { break }
    }

    // MARK: The Conversation File

    @Test
    func `two devices that delete the same message write the same bytes, and 6 dot 0's way of deleting loses only the names`() throws {
        let names = [Self.name(Self.one), Self.name(Self.two)].sorted()
        var file = try F.jsonl(id: F.newId(), entries: [])
        for entry in [Self.message("a", [Self.block(Self.two), Self.block(Self.one)]), Self.message("v", parent: "a", ms: 2, [Self.block(Self.three)], versionOf: "a")] {
            file = try ConversationFileWriter.appending(entry, to: file)
        }
        let here = ConversationErasure.erase(ids: ["a"], rev: 1000, in: file), there = ConversationErasure.erase(ids: ["a"], rev: 2000, in: file)
        let merged = try ConversationMerge.merge([here, there]).data
        #expect(try ConversationMerge.merge([there, here]).data == merged && ConversationMerge.merge([merged, file]).data == merged)
        let erased = AttachmentCleanup.erased(in: .parse(merged))
        #expect(names.allSatisfy { erased[$0]?.erasedAt == 2000 }, "the last delete counts")
        #expect(erased[Self.name(Self.three)]?.erasedAt == 2000, "a version goes with its message")
        #expect(String(decoding: merged, as: UTF8.self).contains(#""attachments":["\#(names[0])","\#(names[1])"]"#))

        // As 706 and 707 erase: without the names. Their record is as good, and brings nothing back.
        let line = try #require(ConversationFileContents.parse(file).lines.first)
        let old = ConversationErasure.erasedLine(line, rev: 3000, listsAttachments: false)
        #expect(old.isErased && AttachmentCleanup.erased(in: ConversationFileContents(header: nil, lines: [old])).isEmpty)
    }

    // MARK: Copies And Merges

    @Test
    func `a duplicate has the pictures its messages have, and the original is unchanged`() throws {
        try Self.withICloud("cleanup-duplicate") { _, place in
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])], [Self.one, Self.two])
            try place.erase(["a"], at: Self.now())
            let store = try FDConvStore.open(conversationId: place.id, creation: ConvArea.creation(), root: place.area.conversationsURL)
            defer { store.close() }
            let before = Sandbox.snapshot(of: place.package)
            let copy = try store.duplicate(as: F.newId(), creation: ConvArea.creation(F.creationMs + 5000), root: place.area.conversationsURL)
            #expect(ConversationConflictTests.attachments(copy) == [Self.name(Self.two)])
            #expect(Sandbox.snapshot(of: place.package) == before)
        }
    }

    @Test
    func `a copy of the conversation from before does not bring the picture back once the seven days are over`() throws {
        try Self.withICloud("cleanup-merges") { sandbox, place in
            let entries = [Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])]
            let files = [Self.name(Self.one): Self.one, Self.name(Self.two): Self.two]
            for (days, expected) in [(Int64(8), Set([Self.name(Self.two)])), (1, Set(files.keys))] {
                try? FileManager.default.removeItem(at: place.package)
                try place.write(entries, [Self.one, Self.two])
                let old = try Data(contentsOf: place.jsonl)
                try place.erase(["a"], at: Self.now() - days * Self.day)
                try FileManager.default.removeItem(at: place.package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName))

                // Written again (the old database, a data area merged into another).
                let first = sandbox.folder.appendingPathComponent("\(days)-first.fdconv", isDirectory: true)
                try FileManager.default.copyItem(at: place.package, to: first)
                try ConversationPackage.write(jsonl: old, attachments: files, to: first)
                #expect(Set(ConversationConflictTests.attachments(first)) == expected, "\(days)")

                // Edited in the Files app.
                let second = sandbox.folder.appendingPathComponent("\(days)-second.fdconv", isDirectory: true)
                try FileManager.default.copyItem(at: place.package, to: second)
                let edited = sandbox.folder.appendingPathComponent("\(days)-edited.fdconv", isDirectory: true)
                try ConversationPackage.write(jsonl: old, attachments: files, to: edited)
                _ = try FilesConversationChange.merge(edited, into: second)
                #expect(Set(ConversationConflictTests.attachments(second)) == expected, "\(days)")

                // A conflict version.
                let version = try ConversationConflictTests.version(sandbox, "\(days)", jsonl: old, attachments: files)
                place.versions.add(version, of: place.package)
                #expect(try ConversationConflicts.resolve(package: place.package, versions: place.versions))
                #expect(place.files == expected, "\(days)")
            }
        }
    }

    @Test
    func `an extra file of the conversation goes though it still has a picture deleted long ago`() throws {
        try Self.withICloud("cleanup-extra") { _, place in
            try place.write([Self.message("a", [Self.block(Self.one)])], [])
            let old = try Data(contentsOf: place.jsonl)
            try place.erase(["a"], at: Self.now() - 8 * Self.day)
            let extra = place.package.deletingLastPathComponent().appendingPathComponent("another name.fdconv", isDirectory: true)
            try ConversationPackage.write(jsonl: old, attachments: [Self.name(Self.one): Self.one], to: extra)
            let path = DataAreaScan.relativePath(of: extra, in: place.area.conversationsURL)
            let others = try FilesExtraCopy.others(of: place.id, besides: path, root: place.area.conversationsURL)
            _ = try FilesExtraCopy.remove(extra, others: others)
            #expect(!F.exists(extra) && place.files.isEmpty)
        }
    }

    @Test
    func `cleanup still removes expired attachments when files directory exists and never touches files`() throws {
        try Self.withLocal("cleanup-with-files") { place in
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])], [Self.one, Self.two])
            let filesDir = ConversationPackage.filesURL(package: place.package)
            try FileManager.default.createDirectory(at: filesDir.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
            let userDoc = filesDir.appendingPathComponent("user-notes.txt")
            let hexNamedUserFile = filesDir.appendingPathComponent(Self.name(Self.one))
            let nestedDoc = filesDir.appendingPathComponent("sub/report.csv")
            try Data("keep-me".utf8).write(to: userDoc)
            try Data("keep-hex-named".utf8).write(to: hexNamedUserFile)
            try Data("keep-nested".utf8).write(to: nestedDoc)

            try place.erase(["a"], at: Self.now())
            try place.index(at: Self.now())

            #expect(place.files == [Self.name(Self.two)], "expired attachment in attachments/ must still be cleaned")
            #expect(try Data(contentsOf: userDoc) == Data("keep-me".utf8))
            #expect(try Data(contentsOf: hexNamedUserFile) == Data("keep-hex-named".utf8))
            #expect(try Data(contentsOf: nestedDoc) == Data("keep-nested".utf8))
        }
    }

    @Test
    func `pre-compaction attachments referenced before flowdown compaction are never deleted in local or iCloud cleanup`() throws {
        let sys = PISystemMessage(content: .text("sys"), timestamp: F.creationMs + 10)
        let compaction = ConversationCompaction(summary: "earlier summary", firstKeptEntryId: "b", tokensBefore: 5000, tokensAfter: 800, systemMessage: sys)
        let compactEntry = ConversationEntry(
            id: "c1",
            parentId: "b",
            timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 3),
            body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: try ConversationJSONCoding.encode(compaction)),
        )
        let entries = [
            Self.message("a", [Self.block(Self.one)]),
            Self.message("b", parent: "a", ms: 2, [Self.block(Self.two)]),
            compactEntry,
            Self.message("d", parent: "c1", ms: 4, [Self.block(Self.three)]),
        ]

        try Self.withLocal("cleanup-compaction-local") { place in
            try place.write(entries, [Self.one, Self.two, Self.three])
            try place.erase(["d"], at: Self.now())
            try place.index()
            #expect(place.files == Set([Self.name(Self.one), Self.name(Self.two)]))
        }

        try Self.withICloud("cleanup-compaction-icloud") { _, place in
            let start = Self.now()
            try place.write(entries, [Self.one, Self.two, Self.three])
            try place.erase(["d"], at: start - 8 * Self.day)
            try place.index(at: start)
            try place.look(at: start + Self.hour)
            #expect(place.files == Set([Self.name(Self.one), Self.name(Self.two)]))
        }
    }

    // MARK: The App

    @Test
    func `the index removes the files of a message deleted while it runs, and tells who watches`() async throws {
        try await Sandbox.withAsync("cleanup-index") { sandbox in
            let area = try ConvArea.area(sandbox)
            let place = Self.place(in: area, versions: FakeVersionProvider())
            try place.write([Self.message("a", [Self.block(Self.one)]), Self.message("b", ms: 2, [Self.block(Self.two)])], [Self.one, Self.two])
            let removed = DataAreaNotes<String>()
            let previous = AttachmentCleanup.didRemove
            AttachmentCleanup.didRemove = { removed.add($0) }
            defer { AttachmentCleanup.didRemove = previous }

            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            defer { index.close() }
            func listing() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL) }
            let scanner = ConversationIndexTests.FakeScanner(listing())
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            reconciler.start(initialFullBuild: true)
            await reconciler.drain()
            await reconciler.drain()
            #expect(place.files.count == 2 && removed.all.isEmpty)

            try place.erase(["a"], at: Self.now())
            scanner.push(listing())
            await reconciler.drain()
            try ConvArea.drain(place.id)
            #expect(place.files == [Self.name(Self.two)])
            #expect(removed.all == [place.path])
            await reconciler.stopAndWaitAsync()
        }
    }

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func `the app looks when it is launched and when it comes back, and each time once more`() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let later = Later(), previous = (AttachmentCleanup.network, AttachmentCleanup.later)
            AttachmentCleanup.network = Self.network(isOnline: true)
            AttachmentCleanup.later = { later.add(($0, $1)) }
            defer { (AttachmentCleanup.network, AttachmentCleanup.later) = previous }
            let device = try FilesRequestTests.Device("cleanup-app")
            do {
                let list = device.sandbox.directories.local.appendingPathComponent(AttachmentCleanup.fileName)
                try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
                let gone = try JSONEncoder().encode([AttachmentCleanup.Waiting(package: "2026-01/2026-01-01/gone.fdconv", conversationId: F.newId(), due: 0)])
                try gone.write(to: list)
                try await device.launch()
                #expect(later.all.count == 1)
                #expect(!F.exists(list), "nothing is there any more")

                let center = NotificationCenter.default
                center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                try gone.write(to: list)
                center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                try await ConvTest.waitUntil(timeout: .seconds(10)) { !F.exists(list) }
                #expect(later.all.map(\.seconds) == [660, 660])
            } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }
    #endif
}
