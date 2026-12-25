import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
import SQLite3
@testable import Storage
import Testing

/// 5.x never looked whether its database is damaged. What can be read of such a one is moved at the first start, and it is said
/// that something is missing. One that only cannot be read now is not damaged: the app opens, and the next start tries again.
@Suite(.serialized, .globalAppState)
struct DamagedOldDatabaseTests {
    typealias F = DataAreaFixtures

    private static let ids = (0 ..< 60).map { String(format: "%08x-7777-4777-8777-777777777777", $0 + 0x1000_0000) }
    private static let templateId = "ffff6666-6666-4666-8666-666666666666"
    private static let damagedNote = "This database is damaged. Some messages may be missing or incomplete."
    private static let unreadable = "The old data can't be read. Conversations in it may not be in this version, and they can't be recovered after this."

    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key)) }

    // MARK: What Is Damaged

    enum Damage: CaseIterable, Sendable {
        /// One page in the middle of the table of the conversations: their messages say which there were.
        case conversationPage
        /// With the pages of their messages: of these nothing is left but the id.
        case conversationAndMessagePages
        case messagePage
        case everyConversation, everyMessage
        case indexes
        /// The index of the messages does not fit their table, which the check does not see. That is found halfway: until then the
        /// messages of the first and of the last conversation are not found, and nothing says so.
        case messageIndex
        case header, cutInHalf, empty

        /// The conversations that are there then, and how many are said to be lost.
        var isEveryConversationThere: Bool { [.conversationPage, .messagePage, .everyConversation, .everyMessage, .indexes, .messageIndex].contains(self) }
        var isNothingThere: Bool { [.header, .empty].contains(self) }
    }

    @Test(arguments: Damage.allCases) @MainActor
    func `what can be read is moved at the first start, and the page says what is missing`(_ damage: Damage) async throws {
        try await Self.with("damaged-\(damage)", damage) { device, file, _ in
            let bytes = try Data(contentsOf: file)
            let area = try await device.launch()
            let there = device.conversationIds(in: area)
            #expect(Set(there).isSubset(of: Self.ids))
            #expect((there.count == Self.ids.count) == damage.isEveryConversationThere)
            #expect(there.isEmpty == damage.isNothingThere)
            if !damage.isNothingThere {
                #expect(device.modelFiles(in: area).count == 1 && ModelManager.shared.cloudModels.value.map(\.name) == ["Old 5.x Model"])
                #expect(MCPService.shared.servers.value.map(\.name) == ["Old 5.x Server"])
                #expect(ChatTemplateManager.shared.templates.values.map(\.name) == ["Old Template"])
            }

            let texts = try Self.texts(in: area)
            let titles = Set(device.titlesInApp)
            switch damage {
            case .conversationPage:
                #expect(texts.count == Self.ids.count)
                #expect((1 ..< Self.ids.count).contains(titles.filter { $0.hasPrefix("Chat ") }.count))
            case .everyConversation: #expect(texts.count == Self.ids.count)
            case .everyMessage: #expect(texts.isEmpty && titles.count == Self.ids.count)
            case .messagePage: #expect((1 ..< Self.ids.count).contains(texts.count) && titles.count == Self.ids.count)
            case .indexes, .messageIndex: #expect(texts.count == Self.ids.count && titles.count == Self.ids.count)
            case .conversationAndMessagePages, .cutInHalf, .header, .empty: break
            }

            let page = Self.page
            #expect(page.title == Self.text("All Set"))
            // The index of the ids is in the first half.
            if [.conversationAndMessagePages, .cutInHalf].contains(damage) {
                let lost = Self.ids.count - there.count
                #expect(lost > 1 && page.subtitle == String(format: Self.text("%d conversations could not be read."), lost) + "\n" + Self.text(Self.damagedNote))
                #expect(page.steps[1] == .init(kind: .conversations, status: .warning(count: lost), result: "\(there.count) / \(Self.ids.count)"))
            } else {
                #expect(page.subtitle == Self.text(Self.damagedNote))
                #expect(page.steps[1] == .init(kind: .conversations, status: .warning(count: 0), result: there.isEmpty ? nil : "\(there.count)"))
            }
            #expect(page.steps[0].status == (damage.isNothingThere ? .warning(count: 0) : .completed))
            #expect(page.actionBar.primaryAction == .getStarted && page.deletion == .unavailable)
            #expect(try Self.record(in: area)?.moved == nil, "this is not everything")

            // The app can be used, and no start says it again.
            let new = try await Self.sendInNewConversation(device, area)
            Self.coordinator.endFinishedSession()
            for _ in 1 ... 2 {
                await device.startAgain()
                #expect(Self.coordinator.launchDecision.value == .notNeeded)
                #expect(device.oldDatabaseOpenCount == (damage == .empty ? 1 : 0), "nothing new is in it")
                #expect(device.conversationIds(in: area) == (there + [new]).sorted())
            }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test @MainActor
    func `the row of the finished page counts what failed and what is lost`() {
        var snapshot = MigrationFlowSnapshot(
            progress: .init(phase: .completed), smallFilesCompleted: true, conversationsCompleted: true,
            deviceConversationCount: 40, deviceConversationTotal: 42, oldDatabaseDamage: .init(unreadableIds: ["a", "b", "c"]),
        )
        func page() -> MigrationProgressViewState { .make(from: snapshot, deletion: .offered) }
        let damaged = String(format: Self.text("%d conversations could not be read."), 3) + "\n" + Self.text(Self.damagedNote)
        #expect(page().subtitle == damaged && page().deletion == .unavailable)
        snapshot.oldDatabaseDamage?.unreadableIds = ["a"]
        #expect(page().subtitle == Self.text("1 conversation could not be read.") + "\n" + Self.text(Self.damagedNote))
        snapshot.oldDatabaseDamage = .init(unreadableIds: ["a", "b", "c"])

        (snapshot.conversationFailedCount, snapshot.totalFailedCount) = (2, 2)
        #expect(page().steps[1] == .init(kind: .conversations, status: .warning(count: 5), result: "40 / 45"))
        #expect(page().subtitle == String(localized: "Your original data is untouched. \(2) items could not be updated and remain readable.") + "\n" + damaged)

        // The page waits for iCloud, or stopped there: this may be the last time it is open.
        (snapshot.conversationFailedCount, snapshot.totalFailedCount) = (0, 0)
        (snapshot.showsLegacyCloudStep, snapshot.legacyCloudPullDeferred, snapshot.isUnfinished) = (true, true, true)
        #expect(page().title == Self.text("Update Paused") && page().groups[0].footer == damaged)
        snapshot.progress.phase = .stopped
        #expect(page().groups[0].footer == damaged)
        snapshot.progress.phase = .pullingLegacyCloud
        #expect(page().groups[0].footer == nil, "iCloud may still bring them")
    }

    // MARK: Found Halfway

    @Test @MainActor
    func `what was read before the damage was found is read once more, also after the app was closed, and then no more`() async throws {
        try await Self.with("damaged-halfway", .messageIndex) { device, _, _ in
            let read = OSAllocatedUnfairLock(initialState: [String]())
            // Each start forgets it.
            func count() {
                Self.coordinator.beforeItemHook = { key, _ in
                    guard key.kind == .conversation else { return }
                    let count = read.withLock { read in
                        read.append(key.id)
                        return read.count
                    }
                    if count == 80 { throw CocoaError(.userCancelled) }
                }
            }
            count()
            defer { Self.coordinator.beforeItemHook = nil }
            let area = try await device.launch()
            try #require(read.withLock { $0.count } == 80, "the app is closed after the damage was found")
            #expect(try Self.record(in: area)?.moved == nil)

            await device.startAgain(beforeOpening: count)
            #expect(device.conversationIds(in: area) == Self.ids)
            #expect(try Self.texts(in: area) == Self.ids.map(Self.message))
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote))
            #expect(Self.page.steps[1] == .init(kind: .conversations, status: .warning(count: 0), result: "\(Self.ids.count)"))
            #expect(read.withLock { $0.count } == 80 + Self.ids.count, "each of them once")

            Self.coordinator.endFinishedSession()
            for _ in 1 ... 2 { await device.startAgain(beforeOpening: count) }
            #expect(read.withLock { $0.count } == 80 + Self.ids.count && device.oldDatabaseOpenCount == 0)
            try await Self.migrateData(device)
            #expect(read.withLock { $0.count } == 80 + 2 * Self.ids.count)
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote))
        }
    }

    @Test @MainActor
    func `one that is opened before the migration goes on has its messages, too`() async throws {
        try await Self.with("damaged-opened", .messageIndex) { device, file, _ in
            let count = OSAllocatedUnfairLock(initialState: 0)
            Self.coordinator.beforeItemHook = { key, _ in
                guard key.kind == .conversation else { return }
                let count = count.withLock { count in
                    count += 1
                    return count
                }
                if count == 40 { throw CocoaError(.userCancelled) }
            }
            defer { Self.coordinator.beforeItemHook = nil }
            let area = try await device.launch()
            Self.coordinator.beforeItemHook = nil
            let last = Self.ids[59]
            try #require(try !device.conversationIds(in: area).contains(last) && Self.record(in: area)?.hiddenDamage != nil)

            // The app was started again since: its reader knows nothing of the damage.
            _ = try await DataAreaQueue.conversation(last).perform {
                let reader = LegacySQLiteReader(databaseDir: file.deletingLastPathComponent(), readsDamaged: true)
                defer { reader.close() }
                return try DataAreaMigrationOrchestrator.migrateSingleConversationOnQueue(id: last, area: area, legacyReader: reader)
            }
            #expect(try Self.texts(in: area).contains(Self.message(last)))
            await device.startAgain()
            #expect(try Self.texts(in: area) == Self.ids.map(Self.message))
        }
    }

    @Test @MainActor
    func `what was done here since is not undone when damage is found later`() async throws {
        try await Self.with("damaged-later", nil) { device, file, _ in
            let area = try await device.launch()
            try #require(Self.page.title == Self.text("All Moved"))
            Self.coordinator.endFinishedSession()
            let (deleted, renamed) = (Self.ids[0], Self.ids[59])
            ConversationManager.shared.deleteConversation(identifier: deleted)
            ConversationManager.shared.editConversation(identifier: renamed) { $0.update(\.title, to: "Renamed here") }
            let shorter = ConversationSessionManager.shared.session(for: Self.ids[58])
            await shorter.waitUntilOpen()
            shorter.delete(messageIdentifier: Self.messageId(Self.ids[58]))
            shorter.save()
            await device.settle()
            let left = Self.ids.filter { $0 != deleted }
            let texts = left.filter { $0 != Self.ids[58] }.map(Self.message)
            try #require(Self.texts(in: area) == texts)

            var damaged: Result<Void, any Error> = .success(())
            await device.startAgain { damaged = Result { try Self.damage(file, .messageIndex) } }
            try damaged.get()
            #expect(device.conversationIds(in: area) == left)
            #expect(try Self.texts(in: area) == texts)
            #expect(device.titlesInApp.contains("Renamed here") && !device.titlesInApp.contains(Self.title(renamed)))
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote))
            #expect(try Self.record(in: area)?.moved == nil)
        }
    }

    /// Where the message is that is left out until the damage is found.
    enum LeftOut: CaseIterable, Sendable {
        case start, middle, end

        /// When the two others were written.
        var seconds: [TimeInterval] {
            switch self {
            case .start: [2, 3]
            case .middle: [0.5, 2]
            case .end: [0.25, 0.5]
            }
        }

        func texts(of id: String) -> [String] {
            var texts = others
            texts.insert(message(id), at: seconds.count { $0 < 1 })
            return texts
        }
    }

    @Test(arguments: LeftOut.allCases) @MainActor
    func `a message that was left out at first is back at its place in the chat`(_ leftOut: LeftOut) async throws {
        try await Self.with("damaged-place-\(leftOut)", .messageIndex, adding: Self.addOthers(at: leftOut.seconds)) { device, _, _ in
            let area = try await device.launch()
            for id in [Self.ids[0], Self.ids[59]] {
                let chat = try Self.chat(id, in: area)
                #expect(chat.texts == leftOut.texts(of: id) && chat.otherVersions == 0)
            }
        }
    }

    @Test(arguments: [LeftOut.start, .middle]) @MainActor
    func `what was written here meanwhile stays the last message when one that was left out comes back`(_ leftOut: LeftOut) async throws {
        try await Self.with("damaged-written-\(leftOut)", nil, adding: Self.addOthers(at: leftOut.seconds)) { device, file, whole in
            try Self.leaveMessageIndexBehind(in: file, isFound: false)
            let area = try await device.launch(), id = Self.ids[0]
            try #require(Self.page.title == Self.text("All Moved"))
            try #require(Self.chat(id, in: area).texts == Self.others)
            Self.coordinator.endFinishedSession()
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            session.appendNewMessage(role: .user) { $0.update(\.document, to: "Written here") }
            session.save()
            await device.settle()
            try #require(Self.chat(id, in: area).texts == Self.others + ["Written here"])

            var damaged: Result<Void, any Error> = .success(())
            await device.startAgain {
                damaged = Result {
                    try whole.write(to: file)
                    try Self.damage(file, .messageIndex)
                }
            }
            try damaged.get()
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote))
            let chat = try Self.chat(id, in: area)
            #expect(chat.texts == leftOut.texts(of: id) + ["Written here"] && chat.otherVersions == 0)
        }
    }

    // MARK: Whole Copies

    @Test(arguments: [Damage.conversationPage, .conversationAndMessagePages, .messagePage, .everyConversation, .everyMessage, .header]) @MainActor
    func `the previous iCloud history completes what this device has only in part`(_ damage: Damage) async throws {
        try await Self.with("damaged-cloud-\(damage)", damage, puller: Cloud(ids: Self.ids)) { device, file, _ in
            let bytes = try Data(contentsOf: file)
            let area = try await device.launch()
            #expect(device.conversationIds(in: area) == Self.ids)
            #expect(Set(device.titlesInApp) == Set(Self.ids.map(Self.title)))
            #expect(try Self.texts(in: area) == Self.ids.map(Self.message))
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote), "none of them is lost any more")

            Self.coordinator.endFinishedSession()
            await device.startAgain()
            #expect(Self.coordinator.launchDecision.value == .notNeeded)
            #expect(device.conversationIds(in: area) == Self.ids)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test @MainActor
    func `without the previous iCloud history the page also says what is missing, and it is read later`() async throws {
        let cloud = Cloud(ids: Self.ids)
        cloud.isOffline = true
        try await Self.with("damaged-offline", .conversationAndMessagePages, puller: cloud) { device, _, _ in
            let area = try await device.launch()
            let lost = Self.ids.count - device.conversationIds(in: area).count
            try #require(lost > 1)
            #expect(Self.page.title == Self.text("Update Paused"))
            #expect(Self.page.groups[0].footer == String(format: Self.text("%d conversations could not be read."), lost) + "\n" + Self.text(Self.damagedNote))
            cloud.isOffline = false
            await device.startAgain()
            #expect(device.conversationIds(in: area) == Self.ids)
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle == Self.text(Self.damagedNote))
        }
    }

    @Test(arguments: [Damage.conversationPage, .conversationAndMessagePages, .everyMessage, .messageIndex, .cutInHalf, .header]) @MainActor
    func `Migrate Data makes no duplicates and brings nothing back, and a repaired database brings the rest once`(_ damage: Damage) async throws {
        try await Self.with("damaged-again-\(damage)", damage) { device, file, whole in
            let area = try await device.launch()
            let there = device.conversationIds(in: area)
            let deleted = there.first
            if let deleted {
                ConversationManager.shared.deleteConversation(identifier: deleted)
                await device.settle()
            }
            for _ in 1 ... 2 {
                try await Self.migrateData(device)
                #expect(device.conversationIds(in: area) == there.filter { $0 != deleted })
                #expect(Self.page.title == Self.text("All Set"))
            }

            // Somebody repairs it. No page comes up.
            Self.coordinator.endFinishedSession()
            await device.startAgain { try? whole.write(to: file) }
            #expect(Self.coordinator.launchDecision.value == .notNeeded)
            let left = Self.ids.filter { $0 != deleted }
            #expect(Self.old(device.conversationIds(in: area)) == left)
            #expect(Set(device.titlesInApp).isSuperset(of: left.map(Self.title)))
            #expect(try Self.texts(in: area) == left.map(Self.message))
            #expect(Self.page.title == Self.text("All Moved") && Self.page.steps.allSatisfy { $0.status == .completed })
            #expect(try Self.record(in: area)?.moved != nil)
        }
    }

    /// What a damaged place can leave in a column, also where the check of the database finds nothing.
    enum BadValue: CaseIterable, Sendable {
        case modified, creation, integer, conversation, attachment, duration, dateInJSON, template

        var sql: String {
            let message = messageId(ids[5])
            return switch self {
            case .modified: "UPDATE Message SET modified = 1e300 WHERE objectId = '\(message)'"
            case .creation: "UPDATE Message SET creation = 1e300 WHERE objectId = '\(message)'"
            case .integer: "UPDATE Message SET modified = 9223372036854775807 WHERE objectId = '\(message)'"
            case .conversation: "UPDATE Conversation SET modified = 1e300 WHERE objectId = '\(ids[5])'"
            case .attachment: "UPDATE Attachment SET modified = 1e300 WHERE messageId = '\(message)'"
            case .duration: "UPDATE Message SET role = 'assistant', thinkingDuration = 1e300 WHERE objectId = '\(message)'"
            case .dateInJSON:
                "UPDATE Message SET role = 'assistant', metadata = CAST('{\"version_created_at\":1e300}' AS BLOB) WHERE objectId = '\(message)'"
            case .template: "UPDATE ChatTemplate SET sortIndex = 1e300"
            }
        }
    }

    @Test(arguments: BadValue.allCases, [nil, Damage.conversationPage]) @MainActor
    func `a number that is too large does not stop the app, and the others are moved`(_ value: BadValue, _ damage: Damage?) async throws {
        try await Self.moveWithBadValue(value, damage)
    }

    @MainActor
    private static func moveWithBadValue(_ value: BadValue, _ damage: Damage?) async throws {
        let seed: (SQLiteTestSeeder) throws -> Void = { seeder in
            _ = try seeder.attachmentMake(with: messageId(ids[5])) {
                $0.update(\.name, to: "note.txt")
                $0.update(\.type, to: "text")
                $0.update(\.representedDocument, to: "Note")
            }
            try seeder.exec(value.sql)
        }
        // A whole database has to be read as a whole: the conversation counts as failed there. In a damaged one only the row is lost.
        let isDate = [.modified, .creation, .integer, .conversation, .attachment].contains(value)
        let isConversationLost = isDate && (damage == nil || value == .conversation)
        let isTextLost = isConversationLost || [.modified, .creation, .integer].contains(value)
        try await with("damaged-value-\(value)-\(damage == nil)", damage, adding: seed) { device, _, _ in
            let area = try await device.launch()
            for isAgain in [false, true] {
                if isAgain { await device.startAgain() }
                #expect(device.conversationIds(in: area) == ids.filter { !isConversationLost || $0 != ids[5] })
                #expect(try texts(in: area) == ids.filter { !isTextLost || $0 != ids[5] }.map(message))
                #expect(coordinator.failedItems.value.count == (isDate && damage == nil ? 1 : 0))
                #expect(ChatTemplateManager.shared.templates.values.map(\.name) == ["Old Template"])
            }
        }
    }

    /// What 5.x changed is in a new row. When the page of the old one was never written, that is still there.
    enum OldCopy: CaseIterable, Sendable { case conversation, deletedSince, withoutDate, message, attachment }

    @Test(arguments: OldCopy.allCases) @MainActor
    func `of what is there twice only the row that was changed last is moved`(_ copy: OldCopy) async throws {
        let id = Self.ids[5], file = "a9999999-7777-4777-8777-777777777770"
        try await Self.withTwice(.conversationPage, adding: { seeder in
            switch copy {
            case .conversation: try Self.seedChanged(id, in: seeder)
            case .deletedSince:
                try Self.seedChanged(id, in: seeder)
                try seeder.exec("UPDATE Conversation SET removed = 1 WHERE objectId = '\(Self.other(id))'")
            case .withoutDate:
                try Self.seedChanged(id, in: seeder)
                try seeder.exec("UPDATE Conversation SET modified = 1e300 WHERE objectId = '\(Self.other(id))'")
            // The old row of these is behind the new one: the last one read is not the one that was changed last.
            case .message:
                _ = try seeder.makeMessage(with: id) {
                    $0.update(\.objectId, to: Self.other(Self.messageId(id)))
                    $0.update(\.role, to: .user)
                    $0.update(\.document, to: "Written here")
                    $0.update(\.creation, to: OldAppData.date.addingTimeInterval(1))
                    $0.markModified(OldAppData.date)
                }
            case .attachment:
                for (fileId, name, seconds) in [(file, "new.txt", 60.0), (Self.other(file), "old.txt", 1)] {
                    _ = try seeder.attachmentMake(with: Self.messageId(id)) {
                        $0.update(\.objectId, to: fileId)
                        $0.update(\.name, to: name)
                        $0.update(\.type, to: "text")
                        $0.update(\.representedDocument, to: "Note")
                        $0.markModified(OldAppData.date.addingTimeInterval(seconds))
                    }
                }
            }
        }, ids: [id, Self.messageId(id), file]) { device in
            let area = try await device.launch()
            for isAgain in [false, true] {
                if isAgain { await device.startAgain() }
                #expect(device.conversationIds(in: area) == Self.ids.filter { copy != .deletedSince || $0 != id })
                #expect(device.titlesInApp.filter { $0 == "New title" }.count == (copy == .conversation ? 1 : 0))
                #expect(device.titlesInApp.contains(Self.title(id)) == ![.conversation, .deletedSince].contains(copy))
                #expect(try Self.texts(in: area) == Self.ids.filter { copy != .deletedSince || $0 != id }.map(Self.message))
                guard copy == .attachment else { continue }
                let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
                let text = try String(decoding: ConversationPackage.read(package: package).jsonl, as: UTF8.self)
                #expect(text.contains("new.txt") && !text.contains("old.txt"))
            }
        }
    }

    /// The check of the database does not look whether an id is there twice.
    @Test @MainActor
    func `a conversation that is there twice in a database that is whole does not stop the app`() async throws {
        let id = Self.ids[5]
        try await Self.withTwice(nil, adding: { try Self.seedChanged(id, in: $0) }, ids: [id]) { device in
            let area = try await device.launch()
            #expect(device.conversationIds(in: area) == Self.ids)
            await device.startAgain()
            #expect(device.conversationIds(in: area) == Self.ids && device.titlesInApp.count == Self.ids.count)
        }
    }

    /// Two rows cannot be made with the same id. The second has another one, which is made the same in the file.
    private static func other(_ id: String) -> String { id.dropLast() + "f" }

    private static func seedChanged(_ id: String, in seeder: SQLiteTestSeeder) throws {
        _ = try seeder.conversationMake {
            $0.update(\.objectId, to: other(id))
            $0.update(\.title, to: "New title")
            $0.update(\.shouldAutoRename, to: false)
            $0.update(\.creation, to: OldAppData.date)
            $0.markModified(OldAppData.date.addingTimeInterval(60))
        }
    }

    @MainActor
    private static func withTwice(
        _ damage: Damage?, adding: @escaping (SQLiteTestSeeder) throws -> Void, ids: [String],
        _ body: (SyncedDevice) async throws -> Void,
    ) async throws {
        try await with("damaged-twice", nil, adding: adding) { device, file, _ in
            var data = try Data(contentsOf: file)
            for id in ids {
                while let place = data.range(of: Data(other(id).utf8)) { data.replaceSubrange(place, with: Data(id.utf8)) }
            }
            try data.write(to: file)
            if let damage { try self.damage(file, damage) }
            try await body(device)
        }
    }

    // MARK: Paused in 708 to 710

    @Test(arguments: [Damage.conversationPage, .conversationAndMessagePages, .indexes, .header]) @MainActor
    func `one that was paused in 710 goes on by itself in 711`(_ damage: Damage) async throws {
        try await Self.with("damaged-710-\(damage)", damage) { device, file, _ in
            // It refused all of such a database.
            AppEnvironment.swapForTesting(.init(legacyDatabase: LegacySQLiteReader(databaseDir: file.deletingLastPathComponent())))
            let area = try await device.launch()
            await device.startAgain(waitsForContinue: true)
            try #require(Self.old(device.conversationIds(in: area)).isEmpty && Self.page.title == Self.text("Update Paused"))
            try #require(Self.coordinator.launchDecision.value == .resumeProgress)

            AppEnvironment.lookAgainForLegacyDatabase()
            await device.startAgain(waitsForContinue: true)
            #expect(!Self.coordinator.isAwaitingFirstUpgradeConfirmation, "that was tapped in 710")
            let there = Self.old(device.conversationIds(in: area))
            #expect(there.isEmpty == damage.isNothingThere)
            #expect((there == Self.ids) == damage.isEveryConversationThere)
            #expect(Self.page.title == Self.text("All Set") && Self.page.subtitle.hasSuffix(Self.text(Self.damagedNote)))
            #expect(Self.coordinator.failedItems.value.isEmpty)
            await device.startAgain()
            #expect(Self.coordinator.launchDecision.value == .notNeeded)
        }
    }

    // MARK: Only Not Now

    @Test @MainActor
    func `one that cannot be read now is not damaged, Later leads into the app, and a later start moves everything`() async throws {
        try await Self.with("damaged-not-now", nil) { device, file, _ in
            Self.setReadable(false, file)
            defer { Self.setReadable(true, file) }
            let area = try await device.launch()
            #expect(Self.page.title == Self.text("Update Paused") && Self.page.groups[0].footer == nil)
            #expect(Self.page.actionBar.primaryAction == .tryAgain && Self.page.actionBar.secondaryAction == .dismissLater)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == nil)

            MigrationProgressPage(flow: MigrationFlow(entry: .progress)).handleAction(.dismissLater)
            let new = try await Self.sendInNewConversation(device, area)
            for _ in 1 ... 4 {
                #expect(await device.startAgain(waitsForContinue: true) != nil)
                #expect(!Self.coordinator.isAwaitingFirstUpgradeConfirmation)
                #expect(Self.coordinator.launchDecision.value == .notNeeded, "no page comes up")
                #expect(device.conversationIds(in: area) == [new])
                #expect(Self.coordinator.failedItems.value.isEmpty)
                #expect(MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).oldDatabaseDamage == nil)
            }
            #expect(try Self.texts(in: area) == ["Written here"])

            await device.startAgain { Self.setReadable(true, file) }
            #expect(Self.coordinator.launchDecision.value == .notNeeded)
            #expect(device.conversationIds(in: area) == (Self.ids + [new]).sorted())
            #expect(Self.page.title == Self.text("All Moved"))
            #expect(try Self.record(in: area)?.moved != nil)
        }
    }

    @Test @MainActor
    func `Try Again looks at it again`() async throws {
        try await Self.with("damaged-try-again", nil) { device, file, _ in
            Self.setReadable(false, file)
            defer { Self.setReadable(true, file) }
            let area = try await device.launch()
            try #require(Self.page.title == Self.text("Update Paused"))
            Self.setReadable(true, file)
            await Self.coordinator.retryFromFlow(isReimport: false)
            await device.settle()
            #expect(device.conversationIds(in: area) == Self.ids && Self.page.title == Self.text("All Moved"))
        }
    }

    // MARK: Deleting It

    @Test(arguments: [Damage.conversationPage, .indexes, .messageIndex, .header], [false, true]) @MainActor
    func `both questions say that it cannot be read, and Delete Old Data does nothing before`(_ damage: Damage, isStartedAgain: Bool) async throws {
        try await Self.with("damaged-delete-\(damage)-\(isStartedAgain)", damage, puller: Cloud(ids: [])) { device, file, _ in
            let area = try await device.launch()
            if isStartedAgain {
                Self.coordinator.endFinishedSession()
                await device.startAgain()
            }
            let there = device.conversationIds(in: area)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == nil)
            #expect(await LegacyDataCleanup.eraseMessage(hasSetAsideDatabases: false).hasPrefix(Self.text(Self.unreadable) + "\n\n"))
            let (message, asked) = await LegacyDataCleanup.confirmation()
            #expect(message.hasPrefix(Self.text(Self.unreadable) + "\n\n") && asked.isDatabaseUnreadable)
            #expect(LegacyDataCleanup.canDelete(Self.coordinator.uiSnapshot.value, persisted: .live, hasLegacyDatabase: true))

            await #expect(throws: LegacyDataCleanupError.notChecked) { try await Self.coordinator.moveOldDataBeforeDeletion() }
            try await Self.coordinator.moveOldDataBeforeDeletion(mayBeUnreadable: true)
            await device.settle()
            #expect(device.conversationIds(in: area) == there && F.exists(file))
        }
    }

    // MARK: Helpers

    private static func title(_ id: String) -> String { "Chat \(id.prefix(8)) " + String(repeating: "x", count: 300) }
    private static func message(_ id: String) -> String { "Message of \(id.prefix(8)) " + String(repeating: "y", count: 3000) }

    @MainActor private static var page: MigrationProgressViewState { .make(from: coordinator.uiSnapshot.value) }

    private static func record(in area: any DataArea) throws -> OldDatabaseRecord? {
        try OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area))
    }

    private static func setReadable(_ isReadable: Bool, _ file: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0], ofItemAtPath: file.path)
    }

    /// Without the one the app makes when there is none.
    private static func old(_ found: [String]) -> [String] { found.filter(ids.contains) }

    /// Every message that is there, once for each time it is there.
    private static func texts(in area: any DataArea) throws -> [String] {
        try FDConvStore.packages(root: area.conversationsURL).flatMap { package in
            let text = try String(decoding: ConversationPackage.read(package: package).jsonl, as: UTF8.self)
            let known = ids.map(message) + ["Written here"]
            return known.flatMap { Array(repeating: $0, count: text.components(separatedBy: $0).count - 1) }
        }.sorted()
    }

    private static let others = ["The earlier one", "The later one"]

    /// Two more messages in the first and in the last conversation, whose own is one second old when the damage is found.
    private static func addOthers(at seconds: [TimeInterval]) -> (SQLiteTestSeeder) throws -> Void {
        { seeder in
            for id in [ids[0], ids[59]] {
                for (second, text) in zip(seconds, others) {
                    _ = try seeder.makeMessage(with: id) {
                        $0.update(\.role, to: .user)
                        $0.update(\.document, to: text)
                        $0.update(\.creation, to: OldAppData.date.addingTimeInterval(second))
                        $0.markModified(OldAppData.date.addingTimeInterval(second))
                    }
                }
            }
        }
    }

    /// What the chat shows, and how many other versions of it one can switch to.
    private static func chat(_ id: String, in area: any DataArea) throws -> (texts: [String], otherVersions: Int) {
        let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
        let tree = try ConversationTree(contents: ConversationFileContents.parse(ConversationPackage.read(package: package).jsonl))
        let path = tree.activePath, known = others + [message(id), "Written here"]
        let texts = path.compactMap { entry -> String? in
            guard let line = tree.line(id: entry.id) else { return nil }
            let text = String(decoding: line.raw, as: UTF8.self)
            return known.first { text.contains($0) }
        }
        return (texts, tree.branchPoints(on: path).count + tree.rootBranches().count - 1)
    }

    @MainActor
    private static func sendInNewConversation(_ device: SyncedDevice, _ area: any DataArea) async throws -> String {
        let id = ConversationManager.shared.createNewConversation().id
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        #expect(session.engine?.openError == nil && session.engine != nil)
        session.appendNewMessage(role: .user) { $0.update(\.document, to: "Written here") }
        session.save()
        await device.settle()
        #expect(device.conversationIds(in: area).contains(id.lowercased()))
        return id.lowercased()
    }

    @MainActor
    private static func migrateData(_ device: SyncedDevice) async throws {
        coordinator.endFinishedSession()
        coordinator.openSession()
        try await ConvTest.waitUntil(timeout: .seconds(30)) { coordinator.currentSession == .init(phase: .finished, isRequested: true) }
        await device.settle()
    }

    /// A device whose old database is damaged like this. `body` gets the file, and what it was before.
    @MainActor
    private static func with(
        _ label: String, _ damage: Damage?, puller: (any LegacyCloudKitPulling)? = nil,
        adding: @escaping (SQLiteTestSeeder) throws -> Void = { _ in },
        _ body: (SyncedDevice, URL, Data) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label, puller: puller, oldDatabase: { seeder in
            try seed(seeder)
            try adding(seeder)
        }) { device in
            let file = AppEnvironment.current.legacyDatabase.databaseLocation
            let whole = try Data(contentsOf: file)
            // The device has looked into it already.
            AppEnvironment.current.legacyDatabase.close()
            if let damage { try self.damage(file, damage) }
            try await body(device, file, whole)
        }
    }

    private static func seed(_ seeder: SQLiteTestSeeder) throws {
        for id in ids {
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title(id))
                $0.update(\.shouldAutoRename, to: false)
                $0.update(\.creation, to: OldAppData.date)
                $0.markModified(OldAppData.date)
            }
            _ = try seeder.makeMessage(with: id) {
                $0.update(\.objectId, to: messageId(id))
                $0.update(\.role, to: .user)
                $0.update(\.document, to: message(id))
                $0.update(\.creation, to: OldAppData.date.addingTimeInterval(1))
                $0.markModified(OldAppData.date.addingTimeInterval(1))
            }
        }
        try seeder.insert(ChatTemplateRecord(deviceId: "old-device", objectId: templateId, name: "Old Template", prompt: "Old prompt", creation: OldAppData.date))
        try OldAppData.seedKeysOnly(seeder)
    }

    private static func damage(_ file: URL, _ damage: Damage) throws {
        // The first byte says what a page is: 0x0D has rows of a table, 0x0A those of an index.
        func overwritePages(with rows: [String]) throws {
            try SetAsideDatabaseAppTests.damagePages(of: file) { page in
                page.first == 0x0D && rows.contains { page.range(of: Data($0.utf8)) != nil }
            }
        }
        switch damage {
        case .conversationPage: try overwritePages(with: [title(ids[30])])
        case .messagePage: try overwritePages(with: [message(ids[30])])
        case .conversationAndMessagePages: try overwritePages(with: ids[25 ... 35].flatMap { [title($0), message($0)] })
        case .everyConversation: try overwriteRoot(of: Conversation.tableName, in: file)
        case .everyMessage: try overwriteRoot(of: Message.tableName, in: file)
        case .indexes:
            try SetAsideDatabaseAppTests.damagePages(of: file) { $0.first == 0x0A && $0.range(of: Data(ids[30].utf8)) != nil }
        case .messageIndex: try leaveMessageIndexBehind(in: file)
        case .header:
            var data = try Data(contentsOf: file)
            data.replaceSubrange(0 ..< 16, with: Data(repeating: 0xFF, count: 16))
            try data.write(to: file)
        case .cutInHalf:
            let data = try Data(contentsOf: file)
            try data.prefix(data.count / 2).write(to: file)
        case .empty: try Data().write(to: file)
        }
    }

    /// Puts the index of the messages back to how it was before their table was changed for the last time. A conversation it does not
    /// have has no messages then, and to look for one that is somewhere else by now is an error. Without one (`isFound`) nothing says so.
    private static func leaveMessageIndexBehind(in file: URL, isFound: Bool = true) throws {
        func run(_ sql: String) throws -> Int {
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            try #require(sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            try #require(sqlite3_exec(handle, "PRAGMA journal_mode = DELETE; \(sql)", nil, nil, nil) == SQLITE_OK)
            return try rootPage(of: "_message_conversationId_idx", handle)
        }
        let ends = "WHERE objectId IN ('\(messageId(ids[0]))', '\(messageId(ids[59]))')"
        let page = try run("UPDATE Message SET conversationId = '99999999-7777-4777-8777-777777777777' \(ends)")
        var data = try Data(contentsOf: file)
        let size = Int(data[16]) << 8 | Int(data[17]), place = (page - 1) * size ..< page * size
        let index = Data(data[place])
        // All of it is on one page.
        try #require(index.first == 0x0A)
        let known = ids.map { "WHEN '\(messageId($0))' THEN '\($0)'" }.joined(separator: " ")
        let moved = isFound ? "UPDATE Message SET rowid = rowid + 1000 WHERE objectId = '\(messageId(ids[30]))'" : ""
        _ = try run("UPDATE Message SET conversationId = CASE objectId \(known) END \(ends); \(moved)")
        data = try Data(contentsOf: file)
        data.replaceSubrange(place, with: index)
        try data.write(to: file)
    }

    private static func rootPage(of name: String, _ handle: OpaquePointer?) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try #require(sqlite3_prepare_v2(handle, "SELECT rootpage FROM sqlite_master WHERE name = '\(name)'", -1, &statement, nil) == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Without it no row of the table can be found.
    private static func overwriteRoot(of table: String, in file: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let page = try rootPage(of: table, handle)
        var data = try Data(contentsOf: file)
        let size = Int(data[16]) << 8 | Int(data[17])
        data.replaceSubrange((page - 1) * size ..< page * size, with: Data(repeating: 0xFF, count: size))
        try data.write(to: file)
    }

    /// The whole history of these conversations, dated like the old database.
    private final class Cloud: LegacyCloudKitPulling, @unchecked Sendable {
        private let ids: [String]
        private let offline = OSAllocatedUnfairLock(initialState: false)

        init(ids: [String]) { self.ids = ids }

        var isOffline: Bool {
            get { offline.withLock { $0 } }
            set { offline.withLock { $0 = newValue } }
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            guard !isOffline else { return .deferred("offline") }
            var delta = LegacyPullDelta()
            for id in ids {
                delta.conversations.append(LegacyConversationRow(
                    objectId: id, title: DamagedOldDatabaseTests.title(id), creation: OldAppData.date, shouldAutoRename: false, modified: OldAppData.date,
                ))
                // The id of the message is the one the old database has, as in iCloud.
                delta.messages.append(LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                    objectId: DamagedOldDatabaseTests.messageId(id), creation: OldAppData.date.addingTimeInterval(1),
                    modified: OldAppData.date.addingTimeInterval(1), role: Message.Role.user.rawValue, document: DamagedOldDatabaseTests.message(id),
                )))
            }
            delta.nextChangeToken = Data("whole".utf8)
            return .completed(delta)
        }
    }

    private static func messageId(_ id: String) -> String { "8888" + id.dropFirst(4) }
}
