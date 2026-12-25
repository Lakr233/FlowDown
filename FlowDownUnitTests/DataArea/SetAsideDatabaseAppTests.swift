import AlertController
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// "Try Recovering Database": the conversations of a database 5.x set aside, added to what is here.
@Suite(.serialized, .globalAppState)
struct SetAsideDatabaseAppTests {
    static let missingId = "eeee5555-5555-4555-8555-555555555555"
    static let removedId = "ffff6666-6666-4666-8666-666666666666"
    private static let damagedNote = "This database is damaged. Some messages may be missing or incomplete."
    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private typealias Page = SettingController.SettingContent.SetAsideDatabasesController

    /// Both conversations of `OldAppData` with other messages, one that is only here, and a removed one.
    static func seed(_ seeder: SQLiteTestSeeder) throws {
        try OldAppData.seed(seeder)
        try addConversation(missingId, title: "Only Set Aside", to: seeder)
        try addConversation(removedId, title: "Removed in 5.x", to: seeder)
        try seeder.conversationRemove(conversationWith: removedId)
        try seeder.exec("PRAGMA user_version = 0")
    }

    static func addConversation(_ id: String, title: String, to seeder: SQLiteTestSeeder) throws {
        _ = try seeder.conversationMake {
            $0.update(\.objectId, to: id)
            $0.update(\.title, to: title)
            $0.update(\.shouldAutoRename, to: false)
            $0.update(\.creation, to: OldAppData.date.addingTimeInterval(1000))
        }
        let message = try seeder.makeMessage(with: id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Message of \(title)")
        }
        _ = try seeder.attachmentMake(with: message.objectId) {
            $0.update(\.type, to: "text")
            $0.update(\.name, to: "note.txt")
            $0.update(\.representedDocument, to: "Attachment of \(title)")
        }
    }

    @MainActor
    static func setAside(
        on device: SyncedDevice, name: String = "Objects+Recovery+1700000000", _ seed: (SQLiteTestSeeder) throws -> Void = Self.seed,
    ) throws -> SetAsideDatabase {
        let folder = device.sandbox.folder.appendingPathComponent("\(name).db", isDirectory: true)
        let seeder = try SQLiteTestSeeder(databaseDir: folder)
        try seed(seeder)
        try seeder.checkpointAndClose()
        return try #require(SetAsideDatabase.all(in: device.sandbox.folder).first { $0.directory.lastPathComponent == folder.lastPathComponent })
    }

    static func recover(_ database: SetAsideDatabase) async throws -> SetAsideDatabaseImporter.Result {
        let reader = LegacySQLiteReader(databaseDir: database.directory, readsDamaged: true)
        defer { reader.close() }
        return try await DataAreaMigrationCoordinator.shared.addMissingConversations(from: reader)
    }

    /// Every file under `folder` with its contents.
    static func contents(of folder: URL) throws -> [String: Data] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        return try files.reduce(into: [:]) { result, file in
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
            result[file.path] = try Data(contentsOf: file)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `only what is missing is added, once, and nothing else changes`(isSyncOn: Bool) async throws {
        try await SyncedDevice.with("set-aside", oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(isSyncOn)
            let area = try await device.launch()
            try #require(area.kind == (isSyncOn ? .iCloud : .local))
            let database = try Self.setAside(on: device)
            let source = try Self.contents(of: database.directory)
            let packages = try Self.contents(of: area.conversationsURL)
            let records = try [MigrationStateStore.fileURL(for: area), OldDatabaseRecordStore.fileURL(for: area), MigrationSessionStore.fileURL(for: area)]
                .map { FileManager.default.fileExists(atPath: $0.path) ? try Data(contentsOf: $0) : nil }

            #expect(try await Self.recover(database) == .init(added: 1, unreadable: 0))
            #expect(device.conversationIds(in: area) == (OldAppData.chatIds + [Self.missingId]).sorted())
            #expect(device.titlesInApp == (OldAppData.chatTitles + ["Only Set Aside"]).sorted())
            let after = try Self.contents(of: area.conversationsURL)
            for (path, data) in packages { #expect(after[path] == data, "\(path) was changed") }
            let added = after.filter { packages[$0.key] == nil }
            #expect(added.values.contains { String(decoding: $0, as: UTF8.self).contains("Attachment of Only Set Aside") })
            #expect(!after.keys.contains { $0.contains(Self.removedId) }, "a deletion marker was written")

            #expect(try await Self.recover(database) == .init())
            #expect(try Self.contents(of: area.conversationsURL) == after)
            #expect(try Self.contents(of: database.directory) == source)
            let recordsAfter = try [MigrationStateStore.fileURL(for: area), OldDatabaseRecordStore.fileURL(for: area), MigrationSessionStore.fileURL(for: area)]
                .map { FileManager.default.fileExists(atPath: $0.path) ? try Data(contentsOf: $0) : nil }
            #expect(recordsAfter == records)
        }
    }

    @Test @MainActor
    func `what was deleted in this version stays deleted`() async throws {
        try await SyncedDevice.with("set-aside-deleted", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: Self.missingId)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: marker)
            #expect(try await Self.recover(Self.setAside(on: device)) == .init())
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `a conversation that is here stays as it is, whatever the set-aside one has`() async throws {
        try await SyncedDevice.with("set-aside-same", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let before = try Self.contents(of: area.conversationsURL)
            let database = try Self.setAside(on: device) { seeder in
                try Self.addConversation(OldAppData.chatIds[0].uppercased(), title: "Has More", to: seeder)
                _ = try seeder.makeMessage(with: OldAppData.chatIds[0].uppercased()) { $0.update(\.document, to: "One more") }
            }
            #expect(try await Self.recover(database) == .init())
            #expect(try Self.contents(of: area.conversationsURL) == before)
        }
    }

    @Test @MainActor
    func `what is still to be moved from the database in use is left to the migration`() async throws {
        try await SyncedDevice.with("set-aside-waiting", oldDatabase: OldAppData.seed) { device in
            let waiting = OldAppData.chatIds[0]
            DataAreaMigrationCoordinator.shared.itemFailureHook = { if $0.id == waiting { throw CocoaError(.fileReadUnknown) } }
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == [OldAppData.chatIds[1]])
            #expect(try await Self.recover(Self.setAside(on: device)) == .init(added: 1, leftToMigration: 1))
            #expect(device.conversationIds(in: area) == [OldAppData.chatIds[1], Self.missingId].sorted())

            DataAreaMigrationCoordinator.shared.itemFailureHook = nil
            _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
            #expect(device.conversationIds(in: area) == (OldAppData.chatIds + [Self.missingId]).sorted())
        }
    }

    @Test @MainActor
    func `it waits for a migration that runs, and a second one waits for it`() async throws {
        try await SyncedDevice.with("set-aside-turns", oldDatabase: OldAppData.seed) { device in
            let probe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = probe }
            Self.coordinator.pausesBeforePhase2ForTesting = true
            Self.coordinator.startAtLaunch()
            await Self.coordinator.waitForLaunchReady()
            let area = try #require(FDConvDataArea.activeArea)
            device.sandbox.track(area)
            let database = try Self.setAside(on: device)
            let touched = DataAreaNotes<String>()
            DataAreaFiles.accessProbe = { url in
                if let id = (OldAppData.chatIds + [Self.missingId]).first(where: { url.path.contains(ConversationPackage.shortId($0)) }) { touched.add(id) }
            }
            async let first = Self.recover(database)
            async let second = Self.recover(database)
            try await Task.sleep(for: .milliseconds(500))
            #expect(touched.all.isEmpty && device.conversationIds(in: area).isEmpty)

            Self.coordinator.resumePausedPhase2ForTesting()
            #expect(try await [first, second].sorted { $0.added < $1.added } == [.init(), .init(added: 1)])
            await device.settle()
            #expect(device.conversationIds(in: area) == (OldAppData.chatIds + [Self.missingId]).sorted())
            let start = try #require(touched.all.firstIndex(of: Self.missingId))
            #expect(Set(touched.all[..<start]) == Set(OldAppData.chatIds))
        }
    }

    @Test @MainActor
    func `after the iCloud account changed nothing more is added`() async throws {
        try await SyncedDevice.with("set-aside-account") { device in
            let probe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = probe }
            SyncSettings.setSyncEnabled(true)
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            let database = try Self.setAside(on: device)
            // While the first one is written. The app is told later, and the data of the other account is at the same path.
            let account = device.account
            DataAreaFiles.accessProbe = { url in
                if url.path.contains(ConversationPackage.shortId(Self.missingId)) { account.withLock { $0.token = DataAreaSandbox.tokenB } }
            }
            await #expect(throws: LegacyDataCleanupError.iCloudUnavailable) { try await Self.recover(database) }
            #expect(device.conversationIds(in: area) == [Self.missingId])
            // Nor does another one begin.
            await #expect(throws: LegacyDataCleanupError.iCloudUnavailable) { try await Self.recover(database) }
            #expect(device.conversationIds(in: area) == [Self.missingId])

            DataAreaFiles.accessProbe = probe
            account.withLock { $0.token = DataAreaSandbox.tokenA }
            #expect(try await Self.recover(database) == .init(added: 2))
        }
    }

    @Test @MainActor
    func `one that was only half written when the app was closed is written to its end`() async throws {
        try await SyncedDevice.with("set-aside-half") { device in
            _ = try await device.launch()
            let database = try Self.setAside(on: device)
            // `ConversationPackage.write` makes the folder and the attachments first, and the jsonl at once and last.
            let reader = LegacySQLiteReader(databaseDir: database.directory)
            defer { reader.close() }
            let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: Self.missingId))
            let whole = try LegacyConversationConverter.convert(snapshot, models: { _ in nil })
            let opened = try #require(FDConvDataArea.activeArea)
            let package = opened.conversationsURL.appendingPathComponent(whole.relativePath, isDirectory: true)
            try #require(!whole.attachments.isEmpty)
            for (name, data) in whole.attachments {
                let file = ConversationPackage.attachmentURL(package: package, fileName: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            try #require(FDConvStore.PackageListing(root: area.conversationsURL).damagedPackage(of: Self.missingId) != nil)

            #expect(try await Self.recover(database) == .init(added: 3))
            let written = try ConversationPackage.read(package: package)
            #expect(ConversationFileContents.parse(written.jsonl).header?.id == Self.missingId)
            #expect(written.attachments == whole.attachments)
            #expect(device.titlesInApp.contains("Only Set Aside"))
            #expect(try await Self.recover(database) == .init())
        }
    }

    @Test @MainActor
    func `after an interruption the next run adds the rest`() async throws {
        try await SyncedDevice.with("set-aside-again") { device in
            let area = try await device.launch()
            let database = try Self.setAside(on: device)
            try #require(await Self.recover(database).added == 3)
            let whole = device.conversationIds(in: area)
            // As it is when the app was closed before the last one was written.
            let last = try #require(FDConvStore.packages(root: area.conversationsURL).first { FDConvStore.conversationId(ofPackage: $0) == OldAppData.chatIds[0] })
            try FileManager.default.removeItem(at: last)
            #expect(try await Self.recover(database) == .init(added: 1, unreadable: 0))
            #expect(device.conversationIds(in: area) == whole)
        }
    }

    @Test @MainActor
    func `what is only in a WAL is read, and the files stay as they are`() async throws {
        try await SyncedDevice.with("set-aside-wal") { device in
            let area = try await device.launch()
            let open = device.sandbox.folder.appendingPathComponent("Open.db", isDirectory: true)
            let seeder = try SQLiteTestSeeder(databaseDir: open)
            defer { seeder.close() }
            try seeder.exec("PRAGMA journal_mode = WAL")
            try seeder.exec("PRAGMA wal_autocheckpoint = 0")
            try Self.seed(seeder)
            let folder = device.sandbox.folder.appendingPathComponent("Objects+Recovery+1700000000.db", isDirectory: true)
            try FileManager.default.copyItem(at: open, to: folder)
            try #require(FileManager.default.fileExists(atPath: folder.appendingPathComponent("database.db-wal").path))
            let source = try Self.contents(of: folder)
            #expect(try await Self.recover(#require(SetAsideDatabase.all(in: device.sandbox.folder).first)) == .init(added: 3, unreadable: 0))
            #expect(device.conversationIds(in: area).count == 3)
            #expect(try Self.contents(of: folder) == source)
        }
    }

    @Test @MainActor
    func `a file that is no database is refused and changes nothing`() async throws {
        try await SyncedDevice.with("set-aside-garbage", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let database = try Self.setAside(on: device)
            try Data(repeating: 0x5A, count: 40960).write(to: database.directory.appendingPathComponent("database.db"))
            let before = try Self.contents(of: area.conversationsURL)
            await #expect(throws: LegacySQLiteError.self) { try await Self.recover(database) }
            #expect(try Self.contents(of: area.conversationsURL) == before)
        }
    }

    @Test @MainActor
    func `of a damaged database what can be read is added and the rest is counted`() async throws {
        try await SyncedDevice.with("set-aside-damaged") { device in
            let area = try await device.launch()
            let (database, ids) = try Self.setAsideMany(on: device)
            // One page in the middle of the table of the conversations.
            let file = database.directory.appendingPathComponent("database.db")
            let data = try Self.damagePages(of: file) { $0.range(of: Data("Chat \(ids[100].prefix(8))".utf8)) != nil }

            let result = try await Self.recover(database)
            #expect(result.added > 150)
            #expect(result.unreadable > 0)
            #expect(result.added + result.unreadable == ids.count)
            #expect(result.isDamaged)
            #expect(device.conversationIds(in: area).count == result.added)
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test @MainActor
    func `a damaged index alone loses nothing`() async throws {
        try await SyncedDevice.with("set-aside-index") { device in
            let area = try await device.launch()
            let (database, ids) = try Self.setAsideMany(on: device)
            // Every leaf page of an index with the id, also that of the messages: the first byte says what a page is.
            try Self.damagePages(of: database.directory.appendingPathComponent("database.db")) { page in
                page.first == 0x0A && page.range(of: Data(ids[100].utf8)) != nil
            }
            #expect(try await Self.recover(database) == .init(added: ids.count, isDamaged: true))
            #expect(device.conversationIds(in: area) == ids)
        }
    }

    /// SQLite returns such a text without an error. Only when the check finds something else is it said that something may be missing.
    @Test(arguments: [true, false]) @MainActor
    func `damage inside a long message is only noticed with other damage`(isIndexDamaged: Bool) async throws {
        try await SyncedDevice.with("set-aside-silent-\(isIndexDamaged)") { device in
            let area = try await device.launch()
            let end = "THE-END-OF-A-LONG-MESSAGE"
            let (database, ids) = try Self.setAsideMany(on: device, lastMessage: String(repeating: "long ", count: 4000) + end)
            let file = database.directory.appendingPathComponent("database.db")
            var data = try Data(contentsOf: file)
            var places = 0
            while let place = data.range(of: Data(end.utf8)) {
                data.replaceSubrange(place, with: Data(repeating: UInt8(ascii: "?"), count: end.utf8.count))
                places += 1
            }
            try #require(places > 0)
            try data.write(to: file)
            if isIndexDamaged {
                try Self.damagePages(of: file) { $0.first == 0x0A && $0.range(of: Data(ids[100].utf8)) != nil }
            }

            let result = try await Self.recover(database)
            #expect(result == .init(added: ids.count, isDamaged: isIndexDamaged))
            let package = try #require(FDConvStore.existingPackage(conversationId: ids[199], root: area.conversationsURL))
            let text = try String(decoding: ConversationPackage.read(package: package).jsonl, as: UTF8.self)
            #expect(text.contains("long ?????") && !text.contains(end))
            #expect(Page.texts(for: result).message == (isIndexDamaged ? Self.damagedNote : nil))
        }
    }

    @Test @MainActor
    func `of a file that ends too early what is left is added and it says that some are lost`() async throws {
        try await SyncedDevice.with("set-aside-truncated") { device in
            let area = try await device.launch()
            let (database, _) = try Self.setAsideMany(on: device)
            let file = database.directory.appendingPathComponent("database.db")
            let data = try Data(contentsOf: file)
            try data.prefix(data.count * 7 / 10 / 4096 * 4096).write(to: file)
            let result = try await Self.recover(database)
            #expect(result.added > 0)
            #expect(result.unreadable > 0 && result.isDamaged)
            let texts = try FDConvStore.packages(root: area.conversationsURL).map {
                try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: $0)), as: UTF8.self)
            }
            #expect(texts.count == result.added)
            #expect(texts.contains { $0.contains("Message of Chat") })
        }
    }

    @Test @MainActor
    func `one that only iCloud has is not written a second time`() async throws {
        try await SyncedDevice.with("set-aside-away") { device in
            let area = try await device.launch()
            // Not where this device would write it: only the end of its name says that it may be the same.
            let creation = ConversationTimestamp.milliseconds(of: OldAppData.date.addingTimeInterval(5000))
            let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: Self.missingId, creationMilliseconds: creation)
            try FileManager.default.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataAreaFixtures.placeholder(for: package)
            #expect(try await Self.recover(Self.setAside(on: device)) == .init(added: 2, unreadable: 0))
            #expect(!device.conversationIds(in: area).contains(Self.missingId))
        }
    }

    @Test @MainActor
    func `before iCloud has listed its files nothing is added`() async throws {
        try await SyncedDevice.with("set-aside-unlisted") { device in
            let makeScanner = ConversationManager.makePackageScanner
            defer { ConversationManager.makePackageScanner = makeScanner }
            ConversationManager.makePackageScanner = { _ in SilentListing() }
            DataAreaMigrationCoordinator.shared.firstListingTimeout = 0.3
            let area = try await device.open()
            try #require(area.kind == .iCloud)
            let database = try Self.setAside(on: device)
            await #expect(throws: LegacyDataCleanupError.iCloudUnavailable) { try await Self.recover(database) }
            #expect(device.conversationIds(in: area).isEmpty)
        }
    }

    @Test @MainActor
    func `nothing is added to data of a newer version`() async throws {
        try await SyncedDevice.with("set-aside-newer") { device in
            let area = try await device.launch()
            let database = try Self.setAside(on: device)
            area.access = .readOnly(formatVersion: 99)
            defer { area.access = .readWrite }
            await #expect(throws: DataAreaError.self) { try await Self.recover(database) }
            #expect(device.conversationIds(in: area).isEmpty)
        }
    }

    /// iCloud's listing, which never comes.
    private final class SilentListing: DataAreaPackageScanner, @unchecked Sendable {
        func scan() -> DataAreaDiscovery { DataAreaDiscovery() }
        func start(onUpdate _: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {}
        func triggerScan() {}
        func stop() {}
    }

    @MainActor
    private static func setAsideMany(on device: SyncedDevice, lastMessage: String? = nil) throws -> (SetAsideDatabase, [String]) {
        let ids = (0 ..< 200).map { String(format: "%08x-7777-4777-8777-777777777777", $0 + 0x1000_0000) }
        let database = try setAside(on: device) { seeder in
            for id in ids { try addConversation(id, title: "Chat \(id.prefix(8)) " + String(repeating: "x", count: 300), to: seeder) }
            if let lastMessage { _ = try seeder.makeMessage(with: ids[199]) { $0.update(\.document, to: lastMessage) } }
        }
        return (database, ids)
    }

    /// Overwrites the pages that `isWanted`, and returns what the file is then.
    @discardableResult
    static func damagePages(of file: URL, where isWanted: (Data) -> Bool) throws -> Data {
        var data = try Data(contentsOf: file)
        let size = Int(data[16]) << 8 | Int(data[17])
        let starts = stride(from: size, to: data.count, by: size).filter { isWanted(Data(data[$0 ..< $0 + size])) }
        try #require(!starts.isEmpty)
        for start in starts { data.replaceSubrange(start ..< start + size, with: Data(repeating: 0xFF, count: size)) }
        try data.write(to: file)
        return data
    }

    @Test @MainActor
    func `erasing all data takes the set-aside databases with it, but only when it succeeds`() async throws {
        try await SyncedDevice.with("set-aside-erase", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            _ = try Self.setAside(on: device)
            _ = try Self.setAside(on: device, name: "Objects+Replaced+1700000001.5")
            let all = { SetAsideDatabase.all(in: device.sandbox.folder).count }
            try #require(all() == 2)

            let packages = FDConvStore.packages(root: area.conversationsURL)
            func setLocked(_ isLocked: Bool) {
                for package in packages { try? FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: package.path) }
            }
            defer { setLocked(false) }
            setLocked(true)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            setLocked(false)
            #expect(all() == 2)

            await device.settle()
            let copy = try Self.makeStaleCopy()
            try await DataMaintenance.eraseAllData()
            #expect(all() == 0)
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            #expect(!FileManager.default.fileExists(atPath: device.sandbox.folder.appendingPathComponent("Objects.db").path))
        }
    }

    @Test @MainActor
    func `the row, the page and both texts follow the set-aside databases`() async throws {
        try await SyncedDevice.with("set-aside-row") { device in
            _ = try await device.launch()
            let page = SettingController.SettingContent.MaintenanceController()
            page.loadViewIfNeeded()
            await page.loadSetAsideDatabases()
            #expect(page.setAsideDatabasesContainer?.isHidden == true)
            let plain = page.deleteLegacyDataRow?.descriptionLabel.text

            _ = try Self.setAside(on: device)
            await page.loadSetAsideDatabases()
            #expect(page.setAsideDatabasesContainer?.isHidden == false)
            #expect(page.legacyDataHeaderContainer?.isHidden == false)
            #expect(page.deleteLegacyDataRow?.descriptionLabel.text != plain)
            let erase = LegacyDataCleanup.eraseMessage
            #expect(await erase(true) != erase(false))
        }
    }

    /// A copy of a database, as it stays when the app is closed while it reads one.
    private static func makeStaleCopy(process: Int32 = ProcessInfo.processInfo.processIdentifier) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlowDownLegacySnapshot-\(process)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("chats".utf8).write(to: folder.appendingPathComponent("database.db"))
        return folder
    }

    @Test @MainActor
    func `copies nobody reads any more are deleted, the one in use is not`() async throws {
        try await SyncedDevice.with("set-aside-copies") { device in
            let (database, ids) = try Self.setAsideMany(on: device)
            try Self.damagePages(of: database.directory.appendingPathComponent("database.db")) { $0.first == 0x0A && $0.range(of: Data(ids[100].utf8)) != nil }
            let before = LegacySQLiteReader.activeSnapshotDirectoryNames
            let reader = LegacySQLiteReader(databaseDir: database.directory, readsDamaged: true)
            defer { reader.close() }
            _ = try reader.legacyReadableConversations()
            let name = try #require(LegacySQLiteReader.activeSnapshotDirectoryNames.subtracting(before).first)
            let inUse = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
            try #require(FileManager.default.fileExists(atPath: inUse))

            // No process has the second id.
            let stale = try [Self.makeStaleCopy(), Self.makeStaleCopy(process: 9_999_999)]
            LegacySQLiteReader.removeStaleSnapshots()
            #expect(stale.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(FileManager.default.fileExists(atPath: inUse))
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `the row is hidden while old data is moved or waits for Continue, and comes back by itself`(isFirstUpgrade: Bool) async throws {
        try await SyncedDevice.with("set-aside-row-\(isFirstUpgrade)", oldDatabase: OldAppData.seed) { device in
            if isFirstUpgrade {
                await device.startAgain(waitsForContinue: true)
                try #require(Self.coordinator.isAwaitingFirstUpgradeConfirmation)
            } else {
                Self.coordinator.pausesBeforePhase2ForTesting = true
                Self.coordinator.startAtLaunch()
                await Self.coordinator.waitForLaunchReady()
            }
            let database = try Self.setAside(on: device)
            let maintenance = SettingController.SettingContent.MaintenanceController()
            maintenance.loadViewIfNeeded()
            await maintenance.loadSetAsideDatabases()
            try #require(maintenance.setAsideDatabases.count == 1)
            #expect(maintenance.setAsideDatabasesContainer?.isHidden == true)

            // The page may be open since before.
            let page = Page(databases: [database])
            let reads = DataAreaNotes<Bool>()
            page.readDatabase = { _ in reads.add(true) }
            try await Self.inWindow(page) {
                page.check(database)
                try await Self.expectAlert(["Moving Your Data"], on: page)
                try await Self.press("OK", on: page)
            }
            #expect(reads.all.isEmpty)

            if isFirstUpgrade { Self.coordinator.confirmFirstUpgradeMigration() } else { Self.coordinator.resumePausedPhase2ForTesting() }
            await device.settle()
            if let area = FDConvDataArea.activeArea { device.sandbox.track(area) }
            try await ConvTest.waitUntil { maintenance.setAsideDatabasesContainer?.isHidden == false }
        }
    }

    // MARK: The Page

    @Test(arguments: [true, false]) @MainActor
    func `the page checks off the main thread, asks, adds and says what it did`(isDamaged: Bool) async throws {
        try await SyncedDevice.with("set-aside-page-\(isDamaged)") { device in
            let area = try await device.launch()
            let (database, ids) = try Self.setAsideMany(on: device)
            if isDamaged {
                try Self.damagePages(of: database.directory.appendingPathComponent("database.db")) { $0.first == 0x0A && $0.range(of: Data(ids[100].utf8)) != nil }
            }
            let observer = Indicator.presentObserver
            defer { Indicator.presentObserver = observer }
            let said = DataAreaNotes<String>()
            Indicator.presentObserver = { title, _ in said.add(title) }
            let page = Page(databases: [database])
            let onMain = DataAreaNotes<Bool>()
            let read = page.readDatabase
            page.readDatabase = { reader in
                onMain.add(Thread.isMainThread)
                try read(reader)
            }
            let copies = LegacySQLiteReader.activeSnapshotDirectoryNames
            try await Self.inWindow(page) {
                page.check(database)
                try await Self.expectAlert(["Recover This Database?"], on: page)
                #expect(LegacySQLiteReader.activeSnapshotDirectoryNames.subtracting(copies).isEmpty == !isDamaged)
                try await Self.press("Cancel", on: page)
                #expect(device.conversationIds(in: area).isEmpty)
                try await ConvTest.waitUntil { LegacySQLiteReader.activeSnapshotDirectoryNames.isSubset(of: copies) }

                page.check(database)
                try await Self.press("Recover", on: page)
                try await Self.expectAlert(["200 conversations added"] + (isDamaged ? [Self.damagedNote] : []) + ["OK"], on: page)
                try await Self.press("OK", on: page)
                #expect(said.all.isEmpty)
                #expect(device.conversationIds(in: area) == ids)
                try await ConvTest.waitUntil { LegacySQLiteReader.activeSnapshotDirectoryNames.isSubset(of: copies) }
            }
            #expect(onMain.all == [false, false])
        }
    }

    @Test @MainActor
    func `a migration that began before the answer is not waited for`() async throws {
        try await SyncedDevice.with("set-aside-late", oldDatabase: OldAppData.seed) { device in
            let database = try Self.setAside(on: device)
            let page = Page(databases: [database])
            try await Self.inWindow(page) {
                page.check(database)
                try await Self.expectAlert(["Recover This Database?"], on: page)
                Self.coordinator.pausesBeforePhase2ForTesting = true
                Self.coordinator.startAtLaunch()
                await Self.coordinator.waitForLaunchReady()
                try await Self.press("Recover", on: page)
                try await Self.expectAlert(["Moving Your Data"], on: page)
                try await Self.press("OK", on: page)
            }
            Self.coordinator.resumePausedPhase2ForTesting()
            await device.settle()
            let area = try #require(FDConvDataArea.activeArea)
            device.sandbox.track(area)
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `what is said after it names everything that was not added`() {
        let none = Page.texts(for: .init())
        #expect(none.title == "Nothing new" && none.message == nil)
        let one = Page.texts(for: .init(unreadable: 1, leftToMigration: 1))
        #expect(one.message == "1 conversation could not be read.\n1 conversation was not added because it is still in the old data. Try Migrate Data in Maintenance first.")
        let more = Page.texts(for: .init(added: 2, unreadable: 3, leftToMigration: 4, isDamaged: true))
        #expect(more.title == "2 conversations added")
        #expect(more.message == "3 conversations could not be read.\n\(Self.damagedNote)\n4 conversations were not added because they are still in the old data. Try Migrate Data in Maintenance first.")
    }

    @MainActor
    private static func inWindow(_ page: UIViewController, _ body: @MainActor () async throws -> Void) async throws {
        try await withAsyncWindow(root: page, makeKey: true) { window, _ in
            // In a window that is not drawn, an alert is taken down again as soon as it is presented.
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            try await body()
            page.dismiss(animated: false)
        }
    }

    /// Waits for a question or a message, and compares its texts from the first on.
    @MainActor
    private static func expectAlert(_ texts: [String], on page: UIViewController, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try? await ConvTest.waitUntil(timeout: .seconds(60)) { alert(on: page) != nil }
        let shown = alert(on: page).map { Self.texts(in: $0.view) } ?? []
        #expect(shown.starts(with: texts), "\(shown)", sourceLocation: sourceLocation)
    }

    @MainActor
    private static func press(_ title: String, on page: UIViewController) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(60)) { alert(on: page).flatMap { button(title, in: $0.view) } != nil }
        let shown = try #require(alert(on: page))
        try #require(button(title, in: shown.view)).perform(Selector(("tapped")))
        try await ConvTest.waitUntil(timeout: .seconds(20)) { page.presentedViewController !== shown }
    }

    @MainActor
    private static func alert(on page: UIViewController) -> UIViewController? {
        guard let shown = page.presentedViewController as? AlertViewController, !(shown is AlertProgressIndicatorViewController) else { return nil }
        return shown.isBeingPresented || shown.isBeingDismissed ? nil : shown
    }

    @MainActor
    private static func button(_ title: String, in view: UIView) -> UIView? {
        if view.accessibilityLabel == title, view.responds(to: Selector(("tapped"))) { return view }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }

    @MainActor
    private static func texts(in view: UIView) -> [String] {
        let own = (view as? UILabel)?.text ?? (view as? UITextView)?.text
        return [own].compactMap(\.self).filter { !$0.isEmpty } + view.subviews.flatMap(texts(in:))
    }

    @Test
    func `only folders 5.x set aside are listed, newest first`() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Objects.db", "Objects+Recovery+100.db", "Objects+Debug+Recovery+300.db", "Objects+Replaced+200.5.db", "Objects+Recovery+abc.db"] {
            let directory = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(count: 10).write(to: directory.appendingPathComponent("database.db"))
        }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Objects+Recovery+400.db"), withIntermediateDirectories: true)
        let all = SetAsideDatabase.all(in: folder, baseName: "Objects+Debug")
        #expect(all.map(\.directory.lastPathComponent) == ["Objects+Debug+Recovery+300.db", "Objects+Replaced+200.5.db", "Objects+Recovery+100.db"])
        #expect(all.allSatisfy { $0.size == 10 })
    }
}
