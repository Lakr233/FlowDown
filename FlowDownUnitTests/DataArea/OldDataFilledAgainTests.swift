@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// "Delete Old Data" while a conversation that was moved long ago has a file that cannot be read any more: it is filled again
/// from the old data first, and nothing is deleted when that does not work. What was deleted, or is only not downloaded, is no
/// damage.
@Suite(.serialized, .globalAppState)
struct OldDataFilledAgainTests {
    typealias F = DataAreaFixtures

    private struct NothingInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .completed(LegacyPullDelta()) }
    }

    /// The old iCloud history has the older conversation too, as 5.x saved it.
    private struct ChatInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            var delta = LegacyPullDelta()
            delta.conversations = [LegacyConversationRow(
                objectId: OldAppData.chatIds[0], title: OldAppData.chatTitles[0], creation: OldAppData.date, shouldAutoRename: false, modified: OldAppData.date,
            )]
            return .completed(delta)
        }
    }

    private static let chats = OldAppData.chatIds
    private static let texts = ["Private message 1", "Private message 2"]

    // MARK: Filled Again

    enum Damage: CaseIterable, Sendable {
        case firstLine
        case everything
        case noFile
    }

    @Test(arguments: Damage.allCases) @MainActor
    func `a damaged conversation is filled again before the old data is deleted`(damage: Damage) async throws {
        try await Self.withDevice("fill-\(damage)") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let file = ConversationPackage.jsonlURL(package: package)
            // Written in this version, so not in the old data.
            let moved = try Data(contentsOf: file)
            let last = ConversationFileContents.parse(moved).lines.last?.id
            let whole = try ConversationFileWriter.appending(F.entry("written-here", parent: last), to: moved)
            let damaged: Data? = switch damage {
            case .firstLine: Data("{broken\n".utf8) + whole.drop { $0 != UInt8(ascii: "\n") }.dropFirst()
            case .everything: Data("damaged".utf8)
            case .noFile: nil
            }
            await device.startAgain { Self.replace(file, with: damaged) }
            try #require(FDConvStore.conversationId(ofPackage: package) == nil)

            let settings = try SettingsPage(device)
            try await settings.deleteOldData()
            await device.settle()
            #expect(settings.isOldDataDeleted)
            #expect(device.conversationIds(in: area) == Self.chats)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains(Self.texts[0]))
            #expect(text.contains("written-here") == (damage == .firstLine))
            #expect(try Self.keptFiles(in: package) == [damaged].compactMap(\.self), "the damaged file is kept")
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    @Test
    func `a damaged attachment is replaced and kept too, one of a file that can be read is left alone`() throws {
        try DataAreaSandbox.with("fill-attachment") { sandbox in
            let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
            let id = F.newId()
            let picture = ["picture.png": Data("whole".utf8)]
            let package = try F.package(id: id, entries: ["e0"], attachments: picture, root: area.conversationsURL)
            let (file, attachment) = (ConversationPackage.jsonlURL(package: package), ConversationPackage.attachmentURL(package: package, fileName: "picture.png"))
            let whole = try Data(contentsOf: file)
            try Data("broken".utf8).write(to: attachment)

            try ConversationPackage.keepDamagedFiles(of: package, attachments: picture)
            #expect(try FileManager.default.contentsOfDirectory(atPath: package.path).sorted() == ["attachments", "conversation.jsonl"])
            #expect(try Data(contentsOf: attachment) == Data("broken".utf8))

            try Data("damaged".utf8).write(to: file)
            try ConversationPackage.keepDamagedFiles(of: package, attachments: picture)
            try ConversationPackage.write(jsonl: whole, attachments: picture, to: package)
            let filled = try ConversationPackage.read(package: package)
            #expect(filled.jsonl == whole && filled.attachments == picture)
            #expect(try Self.keptFiles(in: package) == [Data("damaged".utf8)])
            #expect(try Self.keptFiles(in: package, of: "picture.png") == [Data("broken".utf8)])
        }
    }

    @Test @MainActor
    func `an open conversation shows what it was filled with`() async throws {
        try await Self.withDevice("fill-open") { device, area in
            let file = try ConversationPackage.jsonlURL(package: Self.package(Self.chats[1], in: area))
            let selected = await device.startAgain { Self.replace(file, with: Data("damaged".utf8)) }
            try #require(selected == Self.chats[1])
            let session = ConversationSessionManager.shared.session(for: Self.chats[1])
            try #require(!session.messages.contains { $0.document == Self.texts[1] })

            let settings = try SettingsPage(device)
            try await settings.deleteOldData()
            #expect(settings.isOldDataDeleted)
            try await ConvTest.waitUntil { session.messages.contains { $0.document == Self.texts[1] } }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `a damaged conversation with a name the person gave it is filled again, or keeps the old data`(isKnown: Bool) async throws {
        try await Self.withDevice("fill-renamed") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let renamed = package.deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true)
            let file = ConversationPackage.jsonlURL(package: renamed)
            if isKnown {
                await device.startAgain { try? FileManager.default.moveItem(at: package, to: renamed) }
                try #require(device.conversationIds(in: area) == Self.chats)
                await device.startAgain { Self.replace(file, with: Data("damaged".utf8)) }
            } else {
                // Nobody has seen it under its new name while it said whose it is.
                await device.startAgain {
                    try? FileManager.default.moveItem(at: package, to: renamed)
                    Self.replace(file, with: Data("damaged".utf8))
                }
            }

            let settings = try SettingsPage(device)
            if isKnown {
                try await settings.deleteOldData()
                #expect(settings.isOldDataDeleted)
                #expect(try String(contentsOf: file, encoding: .utf8).contains(Self.texts[0]))
                #expect(device.conversationIds(in: area) == Self.chats)
            } else {
                let error = await #expect(throws: LegacyDataCleanupError.unreadableFile(name: "My trip")) { try await settings.deleteOldData() }
                let message = try #require(error?.localizedDescription)
                #expect(message.contains("My trip") && !message.contains(".fdconv"))
                #expect(settings.isOldDataUntouched)
                #expect(device.conversationIds(in: area) == [Self.chats[1]], "it may be deleted: it is not made again")
            }
            await device.settle()
        }
    }

    @Test @MainActor
    func `a file that cannot be read and may be an old conversation is named when it keeps the old data`() async throws {
        try await Self.withDevice("fill-named") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let renamed = package.deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true)
            await device.startAgain {
                try? FileManager.default.moveItem(at: package, to: renamed)
                Self.replace(ConversationPackage.jsonlURL(package: renamed), with: Data("damaged".utf8))
            }
            await #expect(throws: UnreadableConversationFile(name: "My trip.fdconv")) {
                try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
                }
            }
            await device.settle()
        }
    }

    @Test @MainActor
    func `of several files that cannot be read the first is named, on this device by the title Files shows`() async throws {
        try await SyncedDevice.with("fill-titled", puller: NothingInOldCloud(), oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            let area = try await device.launch()
            try #require(area.kind == .local)
            let packages = try Self.chats.map { try Self.package($0, in: area) }
            await device.startAgain {
                for (package, name) in zip(packages, ["My trip", "Your trip"]) {
                    let file = ConversationPackage.jsonlURL(package: package)
                    let rest = (try? Data(contentsOf: file))?.drop { $0 != UInt8(ascii: "\n") } ?? Data()
                    Self.replace(file, with: Data("{broken".utf8) + rest)
                    try? FileManager.default.moveItem(at: package, to: package.deletingLastPathComponent().appendingPathComponent("\(name).fdconv"))
                }
            }
            await #expect(throws: UnreadableConversationFile(name: "\(OldAppData.chatTitles[0]).fdconv")) {
                try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
                }
            }
            await device.settle()
        }
    }

    // MARK: Cannot Be Filled

    @Test @MainActor
    func `while a damaged conversation cannot be filled again nothing is deleted`() async throws {
        try await Self.withDevice("fill-fails") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let file = ConversationPackage.jsonlURL(package: package)
            let damaged = Data("damaged".utf8)
            Self.replace(file, with: damaged)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: package.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: package.path) }

            let settings = try SettingsPage(device)
            // Not that something is still to be moved: "Migrate Data" would find nothing.
            await #expect(throws: LegacyDataCleanupError.notChecked) { try await settings.deleteOldData() }
            await device.settle()
            #expect(settings.isOldDataUntouched)
            #expect(try Data(contentsOf: file) == damaged)

            // The person can try again at once.
            #expect(settings.page.deleteLegacyDataContainer?.isHidden == false)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: package.path)
            try await settings.deleteOldData()
            await device.settle()
            #expect(settings.isOldDataDeleted)
            #expect(try String(contentsOf: file, encoding: .utf8).contains(Self.texts[0]))
        }
    }

    // MARK: Not Readable For A Moment

    @Test(arguments: [true, false]) @MainActor
    func `a good file that only cannot be read just now is not replaced by what is in the old data`(isBackInTime: Bool) async throws {
        try await Self.withDevice("fill-moment-\(isBackInTime)") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let file = ConversationPackage.jsonlURL(package: package)
            let moved = try Data(contentsOf: file)
            let last = ConversationFileContents.parse(moved).lines.last?.id
            let whole = try ConversationFileWriter.appending(F.entry("written-here", parent: last), to: moved)
            try whole.write(to: file)
            await device.settle()
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            try #require(FDConvStore.isDamaged(package), "it looks like a damaged one")
            let presenter = ReadableAtTheWrite(of: package, isOn: isBackInTime)
            NSFileCoordinator.addFilePresenter(presenter)
            defer {
                NSFileCoordinator.removeFilePresenter(presenter)
                ReadableAtTheWrite.makeReadable(package)
            }

            let settings = try SettingsPage(device)
            if isBackInTime {
                try await settings.deleteOldData()
            } else {
                await #expect(throws: LegacyDataCleanupError.notChecked) { try await settings.deleteOldData() }
                #expect(settings.isOldDataUntouched)
                ReadableAtTheWrite.makeReadable(package)
            }
            await device.settle()
            #expect(presenter.wasAsked.withLock { $0 }, "it came as far as the write")
            #expect(try String(contentsOf: file, encoding: .utf8).contains("written-here"))
            #expect(try Self.keptFiles(in: package).isEmpty)

            if !isBackInTime { try await settings.deleteOldData() }
            await device.settle()
            #expect(settings.isOldDataDeleted)
            #expect(try String(contentsOf: file, encoding: .utf8).contains("written-here"))
        }
    }

    /// Hears of a write to the package before it happens; the file in it can be read again from then on.
    private final class ReadableAtTheWrite: NSObject, NSFilePresenter, @unchecked Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        let wasAsked = OSAllocatedUnfairLock(initialState: false)
        private let isOn: Bool

        init(of package: URL, isOn: Bool) {
            presentedItemURL = package
            self.isOn = isOn
        }

        func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
            wasAsked.withLock { $0 = true }
            if isOn, let presentedItemURL { Self.makeReadable(presentedItemURL) }
            writer(nil)
        }

        static func makeReadable(_ package: URL) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ConversationPackage.jsonlURL(package: package).path)
        }
    }

    // MARK: Old Record That Cannot Be Read

    enum DeletedOn: CaseIterable, Sendable {
        case thisDevice
        case anotherDevice
    }

    @Test(arguments: DeletedOn.allCases) @MainActor
    func `a deleted conversation whose old record cannot be read is no failure and does not keep the old data`(deletedOn: DeletedOn) async throws {
        try await SyncedDevice.with("unreadable-\(deletedOn)", puller: NothingInOldCloud(), oldDatabase: OldAppData.seed) { device in
            let coordinator = DataAreaMigrationCoordinator.shared
            let chat = Self.chats[0]
            let cannotBeRead: @Sendable (MigrationItemKey) throws -> Void = { if $0.id == chat { throw CocoaError(.fileReadCorruptFile) } }
            coordinator.itemFailureHook = cannotBeRead
            let area = try await device.launch()
            let stateURL = MigrationStateStore.fileURL(for: area)
            try #require(device.conversationIds(in: area) == [Self.chats[1]])
            try #require(MigrationStateStore.read(from: stateURL).failedConversationIds == [chat])

            switch deletedOn {
            case .thisDevice:
                ConversationManager.shared.deleteConversation(identifier: chat)
            case .anotherDevice:
                try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: chat), deletedAt: .max)
            }
            await device.settle()
            try #require(area.deletionMarkers().count == 1)

            await device.startAgain { coordinator.itemFailureHook = cannotBeRead }
            let outcome = try await coordinator.reimportFromPreviousICloud()
            await device.settle()
            #expect(outcome.isEverythingMoved)
            #expect(MigrationStateStore.read(from: stateURL).failedItems.isEmpty)

            let settings = try SettingsPage(device)
            try await settings.deleteOldData()
            await device.settle()
            #expect(settings.isOldDataDeleted)
            #expect(device.conversationIds(in: area) == [Self.chats[1]])
        }
    }

    // MARK: No Damage

    enum Deleted: CaseIterable, Sendable {
        case inFiles
        /// With a deletion marker, while a damaged package is left of it.
        case inApp
    }

    @Test(arguments: Deleted.allCases) @MainActor
    func `control, a deleted conversation neither keeps the old data nor comes back`(deleted: Deleted) async throws {
        try await Self.withDevice("fill-deleted") { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            let file = ConversationPackage.jsonlURL(package: package)
            let damaged = Data("damaged".utf8)
            switch deleted {
            case .inFiles:
                try FileManager.default.removeItem(at: package)
            case .inApp:
                ConversationManager.shared.deleteConversation(identifier: Self.chats[0])
                await device.settle()
                try #require(area.deletionMarkers().count == 1)
                try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
                try damaged.write(to: file)
            }
            await device.startAgain()

            let settings = try SettingsPage(device)
            try await settings.deleteOldData()
            await device.settle()
            #expect(settings.isOldDataDeleted)
            #expect(device.conversationIds(in: area) == [Self.chats[1]])
            #expect((try? Data(contentsOf: file)) == (deleted == .inApp ? damaged : nil))
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `control, one that was moved and is only not downloaded is not taken for damaged`(isInOldCloud: Bool) async throws {
        try await Self.withDevice("fill-evicted", puller: isInOldCloud ? ChatInOldCloud() : NothingInOldCloud()) { device, area in
            let package = try Self.package(Self.chats[0], in: area)
            await device.startAgain {
                try? FileManager.default.removeItem(at: package)
                _ = try? F.placeholder(for: package)
            }

            let settings = try SettingsPage(device)
            if isInOldCloud {
                // What the old iCloud history has is merged into its file, which has to be here for that.
                await #expect(throws: LegacyDataCleanupError.migrationNotFinished) { try await settings.deleteOldData() }
                #expect(settings.isOldDataUntouched)
            } else {
                try await settings.deleteOldData()
                #expect(settings.isOldDataDeleted)
            }
            await device.settle()
            #expect(FDConvStore.packageStatus(of: package) == .notDownloaded, "nothing was written in its place")
        }
    }

    // MARK: How Long It Takes

    @Test @MainActor
    func `looking at every old conversation is quick and not on the main thread`() async throws {
        let count = 362
        let ids = (1 ... count).map { String(format: "%08x-0000-4000-8000-%012x", $0, $0) }
        try await SyncedDevice.with("fill-many", puller: NothingInOldCloud(), oldDatabase: { seeder in
            for (index, id) in ids.enumerated() {
                let date = OldAppData.date.addingTimeInterval(Double(index) * -3600)
                _ = try seeder.conversationMake {
                    $0.update(\.objectId, to: id)
                    $0.update(\.title, to: "Chat \(index)")
                    $0.update(\.creation, to: date)
                }
                for number in 1 ... 2 {
                    _ = try seeder.makeMessage(with: id) {
                        $0.update(\.role, to: number == 1 ? .user : .assistant)
                        $0.update(\.document, to: "Message \(number) of chat \(index)")
                        $0.update(\.creation, to: date.addingTimeInterval(Double(number)))
                    }
                }
            }
        }) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area).count == count)
            let onMain = OSAllocatedUnfairLock(initialState: 0)
            DataAreaMigrationCoordinator.shared.beforeItemHook = { _, _ in
                if Thread.isMainThread { onMain.withLock { $0 += 1 } }
            }

            let start = ContinuousClock.now
            try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
            let elapsed = ConversationFixtureTests.seconds(start)
            #expect(onMain.withLock { $0 } == 0)
            #expect(elapsed < 5)
            FDConv.report("delete old data: \(count) old conversations looked at before the deletion in \(ConversationFixtureTests.format(elapsed)) s")
        }
    }

    // MARK: Helpers

    /// "Delete Old Data" in Settings, with an old iCloud zone that is not one.
    @MainActor
    private final class SettingsPage {
        let page = SettingController.SettingContent.MaintenanceController()
        private let database: URL
        private let zoneDeletions = OSAllocatedUnfairLock(initialState: 0)
        private nonisolated(unsafe) let defaults: UserDefaults
        private let suite: String

        init(_ device: SyncedDevice) throws {
            (defaults, suite) = try StorageUnitTestSupport.makeDefaults("FillAgain")
            database = AppEnvironment.current.legacyDatabase.databaseLocation
            let folder = device.sandbox.folder
            let zoneDeletions = zoneDeletions
            page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
                documentsDirectory: { folder },
                fileManager: .default,
                closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: { zoneDeletions.withLock { $0 += 1 } },
                defaults: defaults,
            )
            page.loadViewIfNeeded()
        }

        deinit { defaults.removePersistentDomain(forName: suite) }

        func deleteOldData() async throws { try await page.performLegacyDataDeletion() }

        var isOldDataDeleted: Bool { !F.exists(database) && zoneDeletions.withLock { $0 } == 1 }
        var isOldDataUntouched: Bool { F.exists(database) && zoneDeletions.withLock { $0 } == 0 }
    }

    @MainActor
    private static func withDevice(
        _ label: String, puller: any LegacyCloudKitPulling = NothingInOldCloud(), _ body: (SyncedDevice, any DataArea) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label, puller: puller, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == chats)
            try await body(device, area)
        }
    }

    private static func package(_ id: String, in area: any DataArea) throws -> URL {
        try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
    }

    /// The damage; `nil` takes the file away and leaves its folder.
    private static func replace(_ file: URL, with data: Data?) {
        do {
            if let data { try data.write(to: file) } else { try FileManager.default.removeItem(at: file) }
        } catch { Issue.record(error) }
    }

    private static func keptFiles(in package: URL, of name: String = "conversation.jsonl") throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: package, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(name + ".corrupt-") }.map { try Data(contentsOf: $0) }
    }
}
