import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// The old database, with a count of how often its whole table of conversations is read.
final class CountingOldDatabase: LegacyDatabaseReading, @unchecked Sendable {
    private let reader: any LegacyDatabaseReading
    private let reads = OSAllocatedUnfairLock(initialState: (all: 0, onMain: 0))

    init(_ reader: any LegacyDatabaseReading) { self.reader = reader }

    var tableReads: Int { reads.withLock { $0.all } }
    var tableReadsOnMain: Int { reads.withLock { $0.onMain } }

    func conversationList() -> [Conversation] {
        let isMain = Thread.isMainThread
        reads.withLock {
            $0.all += 1
            if isMain { $0.onMain += 1 }
        }
        return reader.conversationList()
    }

    var hasBackingDatabase: Bool { reader.hasBackingDatabase }
    var databaseDir: URL { reader.databaseDir }
    var databaseLocation: URL { reader.databaseLocation }
    func close() { reader.close() }
    func legacyAllCloudModels() throws -> [LegacyCloudModelRow] { try reader.legacyAllCloudModels() }
    func legacyAllMCPServers() throws -> [LegacyMCPServerRow] { try reader.legacyAllMCPServers() }
    func legacyAllChatTemplates() throws -> [LegacyChatTemplateRow] { try reader.legacyAllChatTemplates() }
    func legacyAllConversationSummaries() throws -> [LegacyConversationSummary] { try reader.legacyAllConversationSummaries() }
    func legacyConversationIdentifiers() throws -> [Conversation.ID] { try reader.legacyConversationIdentifiers() }
    func legacyConversationChangeDates() throws -> [Conversation.ID: Date] { try reader.legacyConversationChangeDates() }
    func legacyConversationSnapshot(identifier: Conversation.ID) throws -> LegacyConversationSnapshot? {
        try reader.legacyConversationSnapshot(identifier: identifier)
    }

    func legacyModelLookup(localModels: [String: String]) throws -> LegacyConversationConverter.ModelLookup {
        try reader.legacyModelLookup(localModels: localModels)
    }

    func legacyConversationLowerIds(forMessageLowerIds lowerIds: Set<String>) -> Set<String> {
        reader.legacyConversationLowerIds(forMessageLowerIds: lowerIds)
    }

    func legacyMessageLowerIds(forAttachmentLowerIds lowerIds: Set<String>) -> Set<String> {
        reader.legacyMessageLowerIds(forAttachmentLowerIds: lowerIds)
    }

    func conversationWith(identifier: Conversation.ID) -> Conversation? { reader.conversationWith(identifier: identifier) }
    func conversationActiveIdentifiers() throws -> Set<Conversation.ID> { try reader.conversationActiveIdentifiers() }
    func conversationIdentifiersByRemoval() throws -> (active: Set<Conversation.ID>, removed: Set<Conversation.ID>) {
        try reader.conversationIdentifiersByRemoval()
    }

    func listMessages(within conv: Conversation.ID) -> [Message] { reader.listMessages(within: conv) }
    func listMessageTexts(
        within conversationID: Conversation.ID, roles: Set<Message.Role>, includesReasoning: Bool, hiding filter: HiddenReplyFilter?,
    ) -> [MessageTextRecord] {
        reader.listMessageTexts(within: conversationID, roles: roles, includesReasoning: includesReasoning, hiding: filter)
    }

    func messageActivity(roles: Set<Message.Role>, hiding filter: HiddenReplyFilter?) -> [Conversation.ID: ConversationMessageActivity] {
        reader.messageActivity(roles: roles, hiding: filter)
    }

    func attachment(for messageID: String) -> [Attachment] { reader.attachment(for: messageID) }
    func attachmentNames(forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] { reader.attachmentNames(forMessages: messageIDs) }
    func cloudModelList() -> [CloudModel] { reader.cloudModelList() }
    func cloudModel(with identifier: CloudModel.ID) -> CloudModel? { reader.cloudModel(with: identifier) }
    func modelContextServerList() -> [ModelContextServer] { reader.modelContextServerList() }
    func modelContextServerWith(_ identifier: ModelContextServer.ID) -> ModelContextServer? { reader.modelContextServerWith(identifier) }
    func templateList() -> [ChatTemplateRecord] { reader.templateList() }
    func template(with identifier: ChatTemplateRecord.ID) -> ChatTemplateRecord? { reader.template(with: identifier) }
}

/// Many old conversations, with icons and messages as people have them.
@MainActor
enum ManyOldConversations {
    nonisolated static func id(_ index: Int) -> String { String(format: "%08x-0000-4000-8000-%012x", 0x7A00_0000 + index, index) }
    nonisolated static func title(_ index: Int) -> String { "Old conversation \(index)" }

    static let icons: [Data] = "🥳🚀🎨📚🧪🍜🏔️🎧🧭🪴🐳🦊🌈⚽️🍉🛠️🧵🎲🚲🌙".map { String($0).textToImage(size: 64)?.pngData() ?? Data() }

    static func seed(_ count: Int, messages: Int, into seeder: SQLiteTestSeeder) throws {
        let text = String(repeating: "What is said in a conversation, some words and **a little** `markdown`. ", count: 10)
        let conversations = (0 ..< count).map { index in
            let conversation = Conversation(deviceId: Storage.deviceId)
            conversation.update(\.objectId, to: id(index))
            conversation.update(\.title, to: title(index))
            conversation.update(\.icon, to: icons[index % icons.count])
            conversation.update(\.isFavorite, to: index % 9 == 0)
            conversation.update(\.shouldAutoRename, to: false)
            conversation.update(\.creation, to: OldAppData.date.addingTimeInterval(Double(index) * 3600))
            return conversation
        }
        try seeder.insert(conversations: conversations)
        for index in 0 ..< count {
            try seeder.insert(messages: (0 ..< messages).map { number in
                let message = Message(deviceId: Storage.deviceId)
                message.update(\.conversationId, to: id(index))
                message.update(\.role, to: number.isMultiple(of: 2) ? .user : .assistant)
                message.update(\.document, to: "\(number) \(text)")
                message.update(\.creation, to: OldAppData.date.addingTimeInterval(Double(index) * 3600 + Double(number)))
                return message
            })
        }
    }

    /// What the list shows of each conversation, in its order.
    static func rows(_ list: OrderedDictionary<Conversation.ID, Conversation>) -> [String] {
        list.values.map { "\($0.id)|\($0.title)|\($0.icon.count)|\($0.isFavorite)|\($0.shouldAutoRename)|\($0.creation.timeIntervalSince1970)" }
    }
}

/// While the conversations of the old database are moved, the list lies their files over its table. How often that whole table
/// is read is a matter of time, not of how many conversations there are, and no row is ever missing.
@Suite(.serialized, .globalAppState)
struct OldDatabaseReadsTests {
    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private static var manager: ConversationManager { .shared }

    private static func cpuSeconds(_ clock: clockid_t) -> Double {
        var time = timespec()
        guard clock_gettime(clock, &time) == 0 else { return 0 }
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    /// The chat of the test host is of a conversation that is in no list here, and looks for it in the old database each time.
    @MainActor
    private static func blankTheTitleOnScreen() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for main in windows.compactMap({ $0.rootViewController as? MainController }) { main.chatView.title.use(identifier: nil) }
    }

    @Test(arguments: [false, true]) @MainActor
    func `370 conversations are moved with few reads of the whole table and no row missing`(oneFails: Bool) async throws {
        let count = 370
        let all = Set((0 ..< count).map(ManyOldConversations.id))
        try await SyncedDevice.with("reads-many", oldDatabase: { try ManyOldConversations.seed(count, messages: 12, into: $0) }) { device in
            let database = CountingOldDatabase(AppEnvironment.current.legacyDatabase)
            AppEnvironment.swapForTesting(.init(legacyDatabase: database))
            let failing = ManyOldConversations.id(200)
            if oneFails {
                Self.coordinator.itemFailureHook = { if $0.id == failing { throw CocoaError(.fileReadCorruptFile) } }
            }
            Self.blankTheTitleOnScreen()
            Self.manager.scanAll()
            let atStart = ManyOldConversations.rows(Self.manager.conversations.value)
            #expect(atStart.count == count)
            // Chats that earlier tests left behind do the same, each with every list.
            let readsBySelf = database.tableReadsOnMain
            Self.manager.conversations.send(Self.manager.conversations.value)
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            let readsByOthers = database.tableReadsOnMain - readsBySelf
            var published = 0
            var fewest = Int.max
            let subscription = Self.manager.conversations.dropFirst().sink { list in
                published += 1
                fewest = min(fewest, all.intersection(list.keys).count)
            }
            defer { subscription.cancel() }

            let readsBefore = (database.tableReads, database.tableReadsOnMain)
            let (cpu, mainCPU, start) = (Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID), Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID), ContinuousClock.now)
            _ = try await device.launch()
            let time = start.duration(to: .now) / .seconds(1)
            let (cpuUsed, mainCPUUsed) = (Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID) - cpu, Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - mainCPU)
            let (reads, readsOnMain) = (database.tableReads - readsBefore.0, database.tableReadsOnMain - readsBefore.1)
            print("[OLD-DB-READS] conversations=\(count) oneFails=\(oneFails) tableReads=\(reads) onMain=\(readsOnMain) byOthers=\(readsByOthers) lists=\(published) "
                + String(format: "wall=%.2fs cpu=%.2fs mainCPU=%.2fs", time, cpuUsed, mainCPUUsed))

            #expect(Double(readsOnMain - readsByOthers * published) <= time + 8, "\(readsOnMain) reads in \(time) s")
            #expect(fewest == count, "a row was missing")
            #expect(Self.coordinator.failedItems.value.map(\.id) == (oneFails ? [failing] : []))
            // What is there at the end is what was there before, and what the whole list says when it is made again.
            let atEnd = ManyOldConversations.rows(Self.manager.conversations.value)
            #expect(atEnd == atStart)
            Self.manager.scanAll()
            #expect(ManyOldConversations.rows(Self.manager.conversations.value) == atEnd)
        }
    }

    /// The old database stays under the list for as long as one conversation could not be moved: days, maybe for ever.
    @Test @MainActor
    func `with one conversation that could not be moved, a change of another reads the old table not once and shows at once`() async throws {
        try await SyncedDevice.with("reads-failed", oldDatabase: { try ManyOldConversations.seed(6, messages: 2, into: $0) }) { device in
            let database = CountingOldDatabase(AppEnvironment.current.legacyDatabase)
            AppEnvironment.swapForTesting(.init(legacyDatabase: database))
            let (failing, other) = (ManyOldConversations.id(3), ManyOldConversations.id(1))
            Self.coordinator.itemFailureHook = { if $0.id == failing { throw CocoaError(.fileReadCorruptFile) } }
            _ = try await device.launch()
            #expect(Self.coordinator.failedItems.value.map(\.id) == [failing])
            #expect(Self.manager.conversations.value.count == 6)

            let index = try #require(Self.manager.files.activeIndex)
            for round in 1 ... 5 {
                var entry = try #require(try index.entry(id: other))
                entry.title = "Renamed elsewhere \(round)"
                var changes = ConversationIndexChangeSet()
                changes.upserted = [entry]
                let before = database.tableReads
                Self.manager.applyIndexUpdate(changes)
                #expect(database.tableReads == before)
                #expect(Self.manager.conversations.value[other]?.title == entry.title)
            }
            #expect(Self.manager.conversations.value.count == 6 && Self.manager.conversations.value[failing]?.title == ManyOldConversations.title(3))
        }
    }

    // MARK: The Titles for the Files App

    @Test @MainActor
    func `the titles for the Files app are not written again for every conversation, and are all there at the end`() async throws {
        let count = 40
        try await SyncedDevice.with("reads-titles", oldDatabase: { try ManyOldConversations.seed(count, messages: 1, into: $0) }) { device in
            let folder = device.sandbox.folder.appendingPathComponent("MockAppGroup", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Asked for once for each time the file is written.
            let writes = OSAllocatedUnfairLock(initialState: 0)
            ConversationManager.fileProviderContainerURLProvider = {
                writes.withLock { $0 += 1 }
                return folder
            }
            ConversationManager.fileProviderTitleDebounceInterval = .milliseconds(1)
            defer { ConversationManager.resetFileProviderBridgeForTesting() }
            // Each long enough for the file to be written after it.
            Self.coordinator.beforeItemHook = { key, _ in if key.kind == .conversation { Thread.sleep(forTimeInterval: 0.05) } }
            let start = ContinuousClock.now
            _ = try await device.launch()
            let time = start.duration(to: .now) / .seconds(1)
            let url = FileProviderBridgeContract.conversationTitlesURL(containerURL: folder)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { FileProviderTitleSnapshot.read(from: url)?.entries.count == count }
            let written = writes.withLock { $0 }
            print("[OLD-DB-READS] titles.json conversations=\(count) writes=\(written) " + String(format: "wall=%.2fs", time))
            #expect(Double(written) <= time / 5 + 4)
        }
    }

    // MARK: The Title Above the Conversation

    @Test @MainActor
    func `a list with nothing new for the open conversation leaves its title and icon alone`() async throws {
        try await SyncedDevice.with("reads-title", oldDatabase: { try ManyOldConversations.seed(2, messages: 1, into: $0) }) { _ in
            Self.manager.scanAll()
            let id = ManyOldConversations.id(0)
            let bar = ChatView.TitleBar()
            bar.use(identifier: id)
            let image = try #require(bar.icon.image)
            #expect(bar.textLabel.text == ManyOldConversations.title(0))
            for _ in 0 ..< 3 { Self.manager.scanAll() }
            #expect(bar.icon.image === image, "the icon was decoded again")

            // What is new still shows, also in the very same object.
            var list = Self.manager.conversations.value
            let renamed = try #require(list[id])
            renamed.update(\.title, to: "Another title")
            list[id] = renamed
            Self.manager.conversations.send(list)
            #expect(bar.textLabel.text == "Another title")
            renamed.update(\.icon, to: ManyOldConversations.icons[5])
            Self.manager.conversations.send(list)
            #expect(bar.icon.image !== image)
            bar.use(identifier: ManyOldConversations.id(1))
            #expect(bar.textLabel.text == ManyOldConversations.title(1))
            bar.use(identifier: nil)
            #expect(bar.textLabel.text == nil)
        }
    }
}
