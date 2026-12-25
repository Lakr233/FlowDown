@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// A conversation moved to 6.0 on one device (A), where its title, icon and favourite are chosen, while 5.x goes on with it on
/// another (B) that is updated later: what was chosen stays, but for what the person really changed in 5.x since. The same comes
/// out whether B finds the file of A or both files meet as versions in conflict.
@Suite(.serialized, .globalAppState)
struct ConversationChosenInSixTests {
    typealias F = DataAreaFixtures

    private static let id = "f1f1f1f1-0000-4000-8000-0000000000f1"
    private static let begun = Date(timeIntervalSince1970: 1_766_000_000)
    private static func at(_ seconds: Double) -> Date { begun.addingTimeInterval(seconds) }
    private static func ms(_ seconds: Double) -> Int64 { ConversationTimestamp.milliseconds(of: at(seconds)) }
    private static let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    private static let chosen = ConversationInfo(title: "Chosen", icon: .emoji("🦊"), isFavorite: true)

    /// The rows of 5.x when the conversation itself was last changed at `changedAt`, with one message for each of `said`.
    private static func rows(
        title: String = "Old", icon: Data = Self.picture, isFavorite: Bool = false, autoRename: Bool = false, changedAt: Double = 1, said: [Double],
    ) -> LegacyConversationSnapshot {
        LegacyConversationSnapshot(
            conversation: LegacyConversationRow(
                objectId: id, title: title, creation: begun, icon: icon, isFavorite: isFavorite, shouldAutoRename: autoRename, modified: at(changedAt),
            ),
            messages: said.map { seconds in
                LegacyMessageRow(
                    objectId: "a0a0a0a0-0000-4000-8000-\(String(format: "%012d", Int(seconds)))", creation: at(seconds), modified: at(seconds),
                    role: Message.Role.user.rawValue, document: "Said at \(Int(seconds))",
                )
            },
            attachments: [],
        )
    }

    private static func convert(_ rows: LegacyConversationSnapshot) throws -> ConvertedConversation {
        try LegacyConversationConverter.convert(rows, models: FDConv.models)
    }

    /// As 6.0.1 wrote it: the title and the other fields dated right after the last message.
    private static func datedAs601(_ jsonl: Data) -> Data {
        var contents = ConversationFileContents.parse(jsonl)
        let last = contents.lines.compactMap(\.timestampMilliseconds).max() ?? 0
        contents.lines = contents.lines.map { line in
            guard line.id == id + ".title" || line.id == id + ".meta", case var .object(json) = line.json else { return line }
            json["timestamp"] = .string(ConversationTimestamp.string(milliseconds: last + 1))
            return ConversationLine(json: .object(json))
        }
        return contents.serialized()
    }

    /// The file on both devices in the end: A has `before` moved and `choice` made at 100 s, B has `after` moved.
    private static func merged(
        _ before: LegacyConversationSnapshot, choice: ConversationInfo = Self.chosen, isAutomatic: Bool = false, _ after: LegacyConversationSnapshot,
        as601: Bool = false, sourceLocation: SourceLocation = #_sourceLocation,
    ) throws -> ConversationFileContents {
        var result: ConversationFileContents?
        try DataAreaSandbox.with("chosen") { sandbox in
            let area = try ConvArea.area(sandbox)
            let here = try convert(before)
            let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: ms(0))
            try ConversationPackage.write(jsonl: as601 ? datedAs601(here.jsonl) : here.jsonl, attachments: here.attachments, to: package)
            let store = try FDConvStore.open(conversationId: id, creation: begun, root: area.conversationsURL, now: { at(100) })
            if isAutomatic { try store.describe(automatic: choice, replacing: before.conversation.title) } else { try store.describe(choice) }
            try ConvArea.drain(id)
            store.close()
            let url = ConversationPackage.jsonlURL(package: package)
            let fileA = try Data(contentsOf: url)

            let there = try convert(after)
            let conflict = try ConversationMergeTests.expectAlgebra([fileA, there.jsonl, here.jsonl], sourceLocation: sourceLocation)
            try DataAreaMigrationOrchestrator.writeAndVerifyConversation(converted: there, packageURL: package, area: area, existedBefore: true)
            let info = ConversationInfo(contents: ConversationFileContents.parse(conflict))
            #expect(try ConversationInfo(contents: ConvArea.contents(package)) == info, "whatever arrives first", sourceLocation: sourceLocation)
            // The old data is gone through again, on B and, from the old iCloud history, on A.
            for again in [there, here, there] {
                try DataAreaMigrationOrchestrator.writeAndVerifyConversation(converted: again, packageURL: package, area: area, existedBefore: true)
            }
            #expect(try ConversationInfo(contents: ConvArea.contents(package)) == info, "gone through again", sourceLocation: sourceLocation)
            // The dates of 6.0.1 stay where they change nothing.
            if !as601 { #expect(try Data(contentsOf: url) == conflict, sourceLocation: sourceLocation) }
            result = ConversationFileContents.parse(conflict)
        }
        return try #require(result, sourceLocation: sourceLocation)
    }

    @Test(arguments: [false, true])
    func `what was chosen in 6 0 stays when 5 x only went on with the conversation`(as601: Bool) throws {
        let file = try Self.merged(Self.rows(said: [10]), Self.rows(said: [10, 200]), as601: as601)
        #expect(ConversationInfo(contents: file) == ConversationInfo(title: "Chosen", icon: .emoji("🦊"), isFavorite: true, autoRename: false))
        // The branch with the latest message is shown.
        let shown = ConversationTree(data: file.serialized()).activePath.compactMap { $0.id.hasPrefix("a0a0a0a0") ? $0.id.suffix(3) : nil }
        #expect(shown == ["010", "200"])
    }

    @Test(arguments: [false, true])
    func `of what is chosen in 6 0 only the favourite changed in 5 x since is replaced`(as601: Bool) throws {
        let choice = ConversationInfo(title: "Chosen", icon: .emoji("🦊"))
        let file = try Self.merged(
            Self.rows(isFavorite: true, said: [10]), choice: choice, Self.rows(isFavorite: false, changedAt: 150, said: [10, 200]), as601: as601,
        )
        #expect(ConversationInfo(contents: file) == ConversationInfo(title: "Chosen", icon: .emoji("🦊"), isFavorite: false, autoRename: false))
    }

    @Test(arguments: [false, true])
    func `a title given in 5 x since counts, and leaves the favourite and the icon`(as601: Bool) throws {
        let file = try Self.merged(Self.rows(said: [10]), Self.rows(title: "Renamed in 5.x", changedAt: 150, said: [10, 200]), as601: as601)
        #expect(ConversationInfo(contents: file) == ConversationInfo(title: "Renamed in 5.x", icon: .emoji("🦊"), isFavorite: true, autoRename: false))
    }

    @Test
    func `a title given in 5 x before the one of 6 0 is replaced by it`() throws {
        let file = try Self.merged(Self.rows(said: [10]), Self.rows(title: "Renamed in 5.x", changedAt: 50, said: [10, 200]))
        #expect(ConversationInfo(contents: file).title == "Chosen")
    }

    @Test
    func `a title 5 x would still replace by itself does not replace a chosen one`() throws {
        let file = try Self.merged(
            Self.rows(title: "Conversation", autoRename: true, said: [10]), Self.rows(title: "Said at 10", autoRename: true, changedAt: 150, said: [10, 200]),
        )
        #expect(ConversationInfo(contents: file).title == "Chosen")
    }

    @Test
    func `a title 6 0 made up itself stays while 5 x has none, and a title given in 5 x replaces it`() throws {
        let before = Self.rows(title: "Conversation", autoRename: true, said: [10]), automatic = ConversationInfo(title: "Made up in 6.0", autoRename: false)
        let untitled = try Self.merged(
            before, choice: automatic, isAutomatic: true, Self.rows(title: "Conversation", autoRename: true, said: [10, 200]),
        )
        #expect(ConversationInfo(contents: untitled) == ConversationInfo(
            title: "Made up in 6.0", icon: ConversationInfo(contents: untitled).icon, isFavorite: false, autoRename: false,
        ))
        let titled = try Self.merged(before, choice: automatic, isAutomatic: true, Self.rows(title: "Given in 5.x", changedAt: 150, said: [10, 200]))
        #expect(ConversationInfo(contents: titled).title == "Given in 5.x")
    }

    @Test
    func `a title given in 5 x after 6 0 1 moved the conversation counts, also without another message`() throws {
        let file = try Self.merged(
            Self.rows(said: [10]), choice: ConversationInfo(isFavorite: true), Self.rows(title: "Renamed in 5.x", changedAt: 150, said: [10]), as601: true,
        )
        #expect(ConversationInfo(contents: file).title == "Renamed in 5.x" && ConversationInfo(contents: file).isFavorite == true)
    }

    /// The choice waits in `Local/` until the file is there. In 5.x only the favourite was changed since.
    @Test
    func `what was chosen before the file was downloaded stays, but for what 5 x changed later`() throws {
        try DataAreaSandbox.with("chosen-waiting") { sandbox in
            let area = try ConvArea.area(sandbox), root = area.conversationsURL
            let before = try Self.convert(Self.rows(said: [10])), after = try Self.convert(Self.rows(isFavorite: true, changedAt: 150, said: [10, 200]))
            let package = ConversationPackage.packageURL(root: root, conversationId: Self.id, creationMilliseconds: Self.ms(0))
            try ConversationPackage.write(
                jsonl: ConversationMerge.merge([before.jsonl, after.jsonl]).data, attachments: after.attachments, to: package,
            )
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let edit = PendingConversationEdit(
                conversationId: Self.id, packagePath: path, creationMs: Self.ms(0),
                info: ConversationInfo(title: "Chosen", icon: .emoji("🦊"), isFavorite: false), updatedAtMs: Self.ms(100),
            )
            try PendingConversationEdits.record(edit, in: PendingConversationEdits.fileURL(root: root))
            #expect(try PendingConversationEdits.flushIfDownloaded(conversationId: Self.id, packagePath: path, root: root))
            let info = try ConversationInfo(contents: ConvArea.contents(package))
            #expect(info == ConversationInfo(title: "Chosen", icon: .emoji("🦊"), isFavorite: true, autoRename: false))
        }
    }

    @Test(arguments: [false, true])
    func `a file is not written again when the same old data is gone through again`(as601: Bool) throws {
        try DataAreaSandbox.with("chosen-again") { sandbox in
            let area = try ConvArea.area(sandbox)
            let converted = try Self.convert(Self.rows(said: [10, 200]))
            let package = area.conversationsURL.appendingPathComponent(converted.relativePath, isDirectory: true)
            let url = ConversationPackage.jsonlURL(package: package)
            try ConversationPackage.write(
                jsonl: as601 ? Self.datedAs601(converted.jsonl) : converted.jsonl, attachments: converted.attachments, to: package,
            )
            let written = Self.at(0)
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
            let bytes = try Data(contentsOf: url)
            try DataAreaMigrationOrchestrator.writeAndVerifyConversation(converted: converted, packageURL: package, area: area, existedBefore: true)
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == written)
        }
    }

    /// A version that does not know `fd.since` takes one of the two lines as it is. Whichever it takes, one of the two devices finds
    /// nothing to write, so they do not go on writing the file against each other.
    @Test
    func `a device on 6 0 1 and one on this version do not write a file against each other for ever`() throws {
        let earlier = Self.datedAs601(try Self.convert(Self.rows(isFavorite: true, said: [10])).jsonl)
        let later = Self.datedAs601(try Self.convert(Self.rows(isFavorite: false, changedAt: 150, said: [10, 200])).jsonl)
        func mergedAs601(_ files: [Data]) throws -> Data {
            var lines: [String: ConversationLine] = [:]
            let parsed = files.map(ConversationFileContents.parse)
            for line in parsed.flatMap(\.lines) {
                guard let id = line.id else { continue }
                if let current = lines[id], !ConversationMerge.ranks(line, above: current) { continue }
                lines[id] = line
            }
            return ConversationFileContents(header: parsed[0].header, lines: ConversationMerge.ordered(Array(lines.values))).serialized()
        }
        let old = try mergedAs601([earlier, later]), new = try ConversationMerge.merge([earlier, later]).data
        try #require(old != new)
        // Now both are versions of the file in conflict, on both devices.
        #expect(try ConversationMerge.merge([old, new]).data == new)
        let oldAgain = try mergedAs601([old, new])
        #expect(oldAgain == old || oldAgain == new)
        #expect(try mergedAs601([new, oldAgain]) == oldAgain)
        // Titles have no `since`: a file shows the same one in both versions.
        #expect(ConversationFileContents.parse(new).lines.first { $0.id == Self.id + ".title" }?.entryFD["since"] == nil)
    }

    @Test @MainActor
    func `an updated device shows the title and the favourite chosen on the other one`() async throws {
        let chat = OldAppData.chatIds[0]
        try await SyncedDevice.with("chosen-app", oldDatabase: { seeder in
            try OldAppData.seed(seeder)
            _ = try seeder.makeMessage(with: chat) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Said in 5.x after the other device was updated")
                $0.update(\.creation, to: Date().addingTimeInterval(-60))
            }
        }) { device in
            // The other device had the first message only, and the person renamed it there an hour ago.
            let area = try await device.open()
            let row = LegacyConversationRow(
                objectId: chat, title: OldAppData.chatTitles[0], creation: OldAppData.date, shouldAutoRename: false, modified: OldAppData.date,
            )
            let moved = try Self.convert(LegacyConversationSnapshot(conversation: row, messages: [], attachments: []))
            try moved.write(toRoot: area.conversationsURL)
            let store = try FDConvStore.open(
                conversationId: chat, creation: OldAppData.date, root: area.conversationsURL, now: { Date().addingTimeInterval(-3600) },
            )
            try store.describe(ConversationInfo(title: "Chosen", isFavorite: true))
            try ConvArea.drain(chat)
            store.close()

            _ = try await device.launch()
            #expect(device.titlesInApp == ["Chosen", OldAppData.chatTitles[1]])
            #expect(ConversationManager.shared.conversation(identifier: chat)?.isFavorite == true)
        }
    }
}
