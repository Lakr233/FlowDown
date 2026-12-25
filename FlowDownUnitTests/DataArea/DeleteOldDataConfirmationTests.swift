import CloudKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

/// "Delete Old Data" with conversations in the old database that this version does not have (any more): what is asked before,
/// and what happens then.
@Suite(.serialized, .globalAppState)
struct DeleteOldDataConfirmationTests {
    private struct NothingInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .completed(LegacyPullDelta()) }
    }

    private static let chats = OldAppData.chatIds
    private static let usual = "This deletes the data an earlier version of FlowDown kept on this device and in iCloud. It can't be undone. Devices still using an earlier version of FlowDown will no longer see this data. Your data in this version is not affected."
    private static let onlyDevice = "This deletes the data an earlier version of FlowDown kept on this device. It can't be undone. Your data in this version is not affected."
    private static let unreadable = "The old data can't be read. Conversations in it may not be in this version, and they can't be recovered after this."
    private static let unread = "Anything other devices added with an earlier version of FlowDown since you erased all data has not been moved to this version and will be deleted too."
    private static let one = "The old data still has 1 conversation that is not in this version. It can't be recovered after this."
    private static let many = "The old data still has %lld conversations that are not in this version. They can't be recovered after this."

    private static var usualText: String { String(localized: String.LocalizationValue(usual)) }
    private static var oneMissingText: String { String(localized: String.LocalizationValue(one)) + "\n\n" + usualText }

    // MARK: What Is Asked

    @Test @MainActor
    func `with every old conversation in this version the text is as before`() async throws {
        try await Self.withDevice("ask-nothing") { _, _ in
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
            #expect(await LegacyDataCleanup.confirmation().message == Self.usualText)
        }
    }

    @Test @MainActor
    func `the text begins with how many old conversations are not in this version`() async throws {
        try await Self.withDevice("ask-missing") { _, area in
            try FileManager.default.removeItem(at: Self.package(Self.chats[0], in: area))
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1)
            #expect(await LegacyDataCleanup.confirmation().message == Self.oneMissingText)

            try FileManager.default.removeItem(at: Self.package(Self.chats[1], in: area))
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 2)
            let sentence = String(format: String(localized: String.LocalizationValue(Self.many)), 2)
            #expect(await LegacyDataCleanup.confirmation().message == sentence + "\n\n" + Self.usualText)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `signed out, the question says nothing of iCloud`(isSignedOut: Bool) async throws {
        try await Self.withDevice("ask-signed-out") { device, area in
            if isSignedOut { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            try FileManager.default.removeItem(at: Self.package(Self.chats[0], in: area))
            let text = isSignedOut
                ? String(localized: String.LocalizationValue(Self.one)) + "\n\n" + String(localized: String.LocalizationValue(Self.onlyDevice))
                : Self.oneMissingText
            try await withAsyncWindow { _, controller in
                for _ in 1 ... 2 {
                    SettingController.SettingContent.MaintenanceController.presentDeleteLegacyDataConfirmation(from: controller) { _ in }
                }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { controller.presentedViewController is UIAlertController }
                #expect((controller.presentedViewController as? UIAlertController)?.message == text)
                await device.settle()
                #expect(controller.presentedViewController?.presentedViewController == nil, "tapped twice, it is asked once")
                controller.dismiss(animated: false)
            }
        }
    }

    // MARK: What Nothing Brings Back

    @Test @MainActor
    func `a conversation deleted in the app is not counted`() async throws {
        try await Self.withDevice("ask-marker") { device, area in
            ConversationManager.shared.deleteConversation(identifier: Self.chats[0])
            await device.settle()
            try #require(area.deletionMarkers().count == 1)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
            #expect(await LegacyDataCleanup.confirmation().message == Self.usualText)

            // One deleted in Files beside it is.
            try FileManager.default.removeItem(at: Self.package(Self.chats[1], in: area))
            await device.startAgain()
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1)
            #expect(await LegacyDataCleanup.confirmation().message == Self.oneMissingText)
        }
    }

    @Test @MainActor
    func `after Erase All Data of an earlier version none is counted`() async throws {
        try await Self.withDevice("ask-erased") { device, area in
            try await device.eraseKeepingOldDatabase()
            try #require(device.conversationIds(in: area).isEmpty && AppEnvironment.current.legacyDatabase.hasLegacyDatabase)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
            #expect(await LegacyDataCleanup.confirmation().message == String(localized: String.LocalizationValue(Self.unread)) + "\n\n" + Self.usualText)
        }
    }

    @Test @MainActor
    func `with another iCloud account none of the old conversations is counted`() async throws {
        try await Self.withDevice("ask-other-account") { device, _ in
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud && device.conversationIds(in: other).isEmpty)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
            #expect(await LegacyDataCleanup.confirmation().message == Self.usualText)
        }
    }

    // MARK: What Is There

    @Test @MainActor
    func `what is not downloaded, was renamed or was deleted in 5 x is not counted`() async throws {
        try await Self.withDevice("ask-there", oldDatabase: { seeder in
            try OldAppData.seed(seeder)
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: "eeee5555-5555-4555-8555-555555555555")
                $0.update(\.removed, to: true)
            }
        }) { _, area in
            let evicted = try Self.package(Self.chats[0], in: area)
            try FileManager.default.removeItem(at: evicted)
            try DataAreaFixtures.placeholder(for: evicted)
            let package = try Self.package(Self.chats[1], in: area)
            try FileManager.default.moveItem(at: package, to: package.deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true))
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
        }
    }

    @Test @MainActor
    func `without an old database on this device the text is as before`() async throws {
        try await Self.withDevice("ask-no-database") { device, area in
            try FileManager.default.removeItem(at: Self.package(Self.chats[1], in: area))
            device.removeOldDatabase()
            #expect(await LegacyDataCleanup.confirmation().message == Self.usualText)
        }
    }

    // MARK: What Happens Then

    @Test @MainActor
    func `conversations deleted in Files neither hold up Delete Old Data nor come back by it`() async throws {
        try await Self.withDevice("delete-missing") { device, area in
            try FileManager.default.removeItem(at: Self.package(Self.chats[1], in: area))
            await device.startAgain()
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("DeleteOldData")
            defer { defaults.removePersistentDomain(forName: suite) }
            let folder = device.sandbox.folder
            let zoneDeletions = OSAllocatedUnfairLock(initialState: 0)
            let page = SettingController.SettingContent.MaintenanceController()
            page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
                documentsDirectory: { folder },
                fileManager: .default,
                closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: { zoneDeletions.withLock { $0 += 1 } },
                defaults: defaults,
            )
            page.loadViewIfNeeded()
            #expect(page.deleteLegacyDataContainer?.isHidden == false)
            try await page.performLegacyDataDeletion()
            await device.settle()

            #expect(zoneDeletions.withLock { $0 } == 1)
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Objects.db").path))
            #expect(device.conversationIds(in: area) == [Self.chats[0]])
            #expect(ConversationManager.shared.conversations.value.keys.map { $0.lowercased() } == [Self.chats[0]])
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    // MARK: The Texts

    @Test
    func `the sentence is there in every language`() throws {
        let bundle = Bundle(for: MainController.self)
        for language in ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"] {
            let path = try #require(bundle.path(forResource: language, ofType: "lproj"))
            let strings = try #require(Bundle(path: path))
            let onlyDevice = strings.localizedString(forKey: Self.onlyDevice, value: "", table: nil)
            #expect(language == "en" ? onlyDevice == Self.onlyDevice : !onlyDevice.isEmpty && onlyDevice != Self.onlyDevice, "\(language)")
            #expect(!onlyDevice.contains("iCloud") && !onlyDevice.contains("\u{2014}"), "\(language): \(onlyDevice)")
            for key in [Self.one, Self.many, Self.unreadable, Self.unread] {
                let text = strings.localizedString(forKey: key, value: "", table: nil)
                #expect(language == "en" ? text == key : !text.isEmpty && text != key, "\(language): \(text)")
                #expect(text.contains("%lld") == (key == Self.many), "\(language): \(text)")
                #expect(!text.contains("·") && !text.contains("\u{2014}"), "\(language): \(text)")
            }
            if language == "zh-Hans" {
                #expect(strings.localizedString(forKey: Self.many, value: "", table: nil) == "旧版数据中仍有 %lld 个对话不在当前版本中，删除后将无法恢复。")
                #expect(strings.localizedString(forKey: Self.one, value: "", table: nil) == "旧版数据中仍有 1 个对话不在当前版本中，删除后将无法恢复。")
                #expect(strings.localizedString(forKey: Self.unreadable, value: "", table: nil) == "旧版数据无法读取，其中的对话可能尚未迁移到当前版本，删除后将无法恢复。")
            }
        }
    }

    // MARK: Helpers

    @MainActor
    private static func withDevice(
        _ label: String,
        oldDatabase: @escaping (SQLiteTestSeeder) throws -> Void = OldAppData.seed,
        _ body: (SyncedDevice, any DataArea) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label, puller: NothingInOldCloud(), oldDatabase: oldDatabase) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == chats)
            try await body(device, area)
        }
    }

    private static func package(_ id: String, in area: any DataArea) throws -> URL {
        try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
    }
}
