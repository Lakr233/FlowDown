import Foundation
@testable import Storage
import Testing

/// What the step 3 conversation tests share: a registered data area with its local state in the sandbox's `Local/`, as
/// the app registers its own (`DataAreaSetup`), and the conversation's queue drained.
enum ConvArea {
    typealias F = DataAreaFixtures

    /// The sandbox's local data area, registered as the app's, its list of deletions and reply drafts in `Local/`.
    static func area(_ sandbox: DataAreaSandbox, versions: any DataAreaVersionProvider = FakeVersionProvider()) throws -> LocalDataArea {
        let area = try DataAreaFilesTests.area(sandbox, versions: versions)
        DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
        return area
    }

    /// The sandbox's iCloud data area (`container/FlowDown/`), registered, its downloads noted in `downloads`.
    static func iCloudArea(_ sandbox: DataAreaSandbox, versions: any DataAreaVersionProvider = FakeVersionProvider(), downloads: DataAreaNotes<String>) throws -> ICloudDataArea {
        let area = ICloudDataArea(
            rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: DataAreaSandbox.tokenA),
            versions: versions, download: { downloads.add($0.lastPathComponent) },
        )
        try FileManager.default.createDirectory(at: area.conversationsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
        sandbox.register(area)
        DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
        return area
    }

    /// Waits for everything handed to the conversation's queue so far (`appendWithoutWaiting`, `describe`, a delete).
    static func drain(_ id: String) throws { try DataAreaQueue.conversation(id).run {} }

    static func creation(_ ms: Int64 = F.creationMs) -> Date { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) }

    static func contents(_ package: URL) throws -> ConversationFileContents {
        ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)))
    }

    static func titles(_ contents: ConversationFileContents) -> [String] {
        contents.lines.filter { $0.type == ConversationFileFormat.EntryType.sessionInfo }.compactMap { $0.json["name"]?.stringValue }
    }

    /// The `data` of each `flowdown.meta` record, in file order.
    static func metas(_ contents: ConversationFileContents) -> [[String: ConversationJSON]] {
        contents.lines.filter { $0.type == ConversationFileFormat.EntryType.custom && $0.json["customType"]?.stringValue == ConversationFileFormat.CustomType.meta }
            .compactMap { $0.json["data"]?.objectValue }
    }

    /// A user message from another device.
    static func user(_ id: String, parent: String?, ms: Int64, text: String) -> ConversationEntry {
        ConversationEntry(
            id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms),
            body: .message(.user(PIUserMessage(content: .blocks([.text(PITextContent(text: text))]), timestamp: ms))),
        )
    }

    /// A clock a test sets (a store's `now`).
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: Int64
        init(_ ms: Int64) { self.ms = ms }
        func set(_ value: Int64) { lock.withLock { ms = value } }
        var date: Date { lock.withLock { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) } }
    }
}

/// Step 3, commit 3: a conversation's title, icon, favourite and auto-rename as records of its file (mapping 二.1,
/// `ConversationInfo`): a change appends a title record and one `flowdown.meta` record with only the fields that changed;
/// a reader takes, per field, the record latest by (time, id); two devices that changed the conversation offline read the
/// same once their files are merged, whichever merged first. Every test ends with its data area scanned.
@Suite(.serialized, .globalAppState)
struct ConversationInfoRecordTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox
    typealias K = ConversationInfo.Key

    @Test
    func `a change appends records with only what changed, and a reopen reads the latest`() throws {
        try Sandbox.with("info-records") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
            #expect(store.info == ConversationInfo())

            try store.describe(ConversationInfo(title: "First"))
            try store.describe(ConversationInfo(icon: .emoji("🦊"), isFavorite: true))
            try store.describe(ConversationInfo(title: "Second", autoRename: false))
            #expect(try store.describe(ConversationInfo()).isEmpty, "nothing changed: nothing written")
            #expect(store.info == ConversationInfo(title: "Second", icon: .emoji("🦊"), isFavorite: true, autoRename: false), "in memory at once")

            try ConvArea.drain(id)
            let file = try ConvArea.contents(store.packageURL)
            #expect(ConvArea.titles(file) == ["First", "Second"])
            #expect(ConvArea.metas(file) == [[K.iconEmoji: .string("🦊"), K.isFavorite: .bool(true)], [K.autoRename: .bool(false)]])
            #expect(file.lines.count == 4, "records appended, none rewritten")
            #expect(ConversationInfo(contents: file) == store.info)

            // A picture that is no emoji (a template's avatar): its bytes go into the package under the name the record holds.
            let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data("avatar".utf8)
            let name = ConversationAttachmentFile.fileName(for: picture, type: ConversationAttachmentFile.detectType(picture))
            try store.describe(ConversationInfo(icon: .attachment(name)), iconPicture: picture)
            try ConvArea.drain(id)
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: store.packageURL, fileName: name)) == picture)
            #expect(ConvArea.metas(try ConvArea.contents(store.packageURL)).last == [K.icon: .string(name)])

            try store.describe(ConversationInfo(icon: .removed))
            try ConvArea.drain(id)
            #expect(ConvArea.metas(try ConvArea.contents(store.packageURL)).last == [K.iconEmoji: .string("")], "a removed icon is an empty emoji")
            store.close()

            let reopened = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
            #expect(reopened.info == ConversationInfo(title: "Second", icon: .removed, isFavorite: true, autoRename: false))
            reopened.close()
        }
    }

    /// Two devices change the conversation offline, each on its copy of the file; then each merges the other's. Per
    /// field the latest record wins by its time, a tie by its id, wherever the line is: both devices read the same, and
    /// the merged files are the same bytes.
    @Test
    func `two devices' offline changes resolve the same, whichever merges first`() throws {
        try Sandbox.with("info-device-a") { a in
            try Sandbox.with("info-device-b") { b in
                let rootA = try ConvArea.area(a).conversationsURL
                let rootB = try ConvArea.area(b).conversationsURL
                let id = F.newId()
                let packageA = try F.package(id: id, entries: ["m1"], root: rootA)
                let packageB = ConversationPackage.packageURL(root: rootB, conversationId: id, creationMilliseconds: F.creationMs)
                try FileManager.default.createDirectory(at: packageB.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: packageA, to: packageB)

                let clockA = ConvArea.Clock(F.creationMs + 10000)
                let clockB = ConvArea.Clock(F.creationMs + 20000)
                let storeA = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: rootA, now: { clockA.date })
                let storeB = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: rootB, now: { clockB.date })
                try storeA.describe(ConversationInfo(title: "From A"))
                try storeB.describe(ConversationInfo(title: "From B", isFavorite: true))
                clockA.set(F.creationMs + 30000)
                try storeA.describe(ConversationInfo(autoRename: false))
                // The same time on both: the record with the greater id wins.
                clockA.set(F.creationMs + 40000)
                clockB.set(F.creationMs + 40000)
                let iconA = try #require(try storeA.describe(ConversationInfo(icon: .emoji("🦊"))).first)
                let iconB = try #require(try storeB.describe(ConversationInfo(icon: .emoji("🐼"))).first)
                #expect(iconA.timestamp == iconB.timestamp)
                try ConvArea.drain(id)
                storeA.close()
                storeB.close()

                let fileA = try Data(contentsOf: ConversationPackage.jsonlURL(package: packageA))
                let fileB = try Data(contentsOf: ConversationPackage.jsonlURL(package: packageB))
                let mergedAB = try ConversationMerge.merge([fileA, fileB]).data
                let mergedBA = try ConversationMerge.merge([fileB, fileA]).data
                #expect(mergedAB == mergedBA)
                let tieWinner = iconA.id.utf8.lexicographicallyPrecedes(iconB.id.utf8) ? "🐼" : "🦊"
                let expected = ConversationInfo(title: "From B", icon: .emoji(tieWinner), isFavorite: true, autoRename: false)
                let merged = ConversationFileContents.parse(mergedAB)
                #expect(ConversationInfo(contents: merged) == expected)
                #expect(ConversationInfo(lines: merged.lines.reversed()) == expected, "where a line is does not count")
                #expect(ConversationInfo(lines: ConversationFileContents.parse(fileA).lines + ConversationFileContents.parse(fileB).lines) == expected)
                #expect(ConversationInfo(lines: ConversationFileContents.parse(fileB).lines + ConversationFileContents.parse(fileA).lines) == expected)
            }
        }
    }

    /// An erased record sets nothing; a meta record sets only the fields it holds.
    @Test
    func `an erased record sets nothing, a meta record only its fields`() throws {
        try Sandbox.with("info-erased") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let clock = ConvArea.Clock(F.creationMs + 1000)
            let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root, now: { clock.date })
            try store.describe(ConversationInfo(title: "Kept", isFavorite: true))
            clock.set(F.creationMs + 2000)
            let later = try store.describe(ConversationInfo(title: "Erased"))
            try ConvArea.drain(id)
            store.close()
            let file = try ConvArea.contents(store.packageURL)
            let lines = file.lines.map { line in
                later.contains { $0.id == line.id } ? ConversationLine(json: ConversationErasure.erasedJSON(line.json, rev: F.creationMs + 3000)) : line
            }
            #expect(ConversationInfo(lines: lines) == ConversationInfo(title: "Kept", isFavorite: true))
        }
    }
}
