import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The 5.x database when the app is started again, by the way `main.swift` goes: its managers and the chat selection are made,
/// and a chat may be opened, before the data area is open and it is known what of the old data belongs in it.
@Suite(.serialized, .globalAppState)
struct OldDataAtLaunchTests {
    typealias F = DataAreaFixtures

    private static let chatOfB = "eeee5555-5555-4555-8555-555555555555"
    private static let newestOldChat = OldAppData.chatIds[1]

    /// What opens the newest 5.x chat.
    enum Opener: CaseIterable, Sendable {
        /// Nothing but the launch.
        case launch
        /// Something else, before the data area is open.
        case linkBefore
        /// Something else, once the launch is done.
        case linkAfter
    }

    // MARK: What Is Left Of It Belongs Nowhere

    @Test(arguments: Opener.allCases) @MainActor
    func `after Erase All Data with sync off the next launch brings no old chat back`(opener: Opener) async throws {
        try await SyncedDevice.with("launch-erased", oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            let area = try await device.launch()
            try #require(area.kind == .local)
            try #require(device.conversationIds(in: area) == OldAppData.chatIds)
            try await DataMaintenance.eraseAllData()
            await device.settle()
            try #require(device.conversationIds(in: area).isEmpty)

            try await Self.start(device, opener)
            let chats = try device.conversationIds(in: #require(FDConvDataArea.activeArea))
            #expect(Set(chats).isDisjoint(with: OldAppData.chatIds), "chats on the device: \(chats)")
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles), "chats in the app: \(device.titlesInApp)")
        }
    }

    @Test(arguments: Opener.allCases) @MainActor
    func `with another iCloud account the next launch puts no old chat into it`(opener: Opener) async throws {
        try await SyncedDevice.with("launch-other", oldDatabase: OldAppData.seed) { device in
            let areaA = try await device.launch()
            try #require(device.conversationIds(in: areaA) == OldAppData.chatIds)
            let rootB = device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            try F.package(id: Self.chatOfB, entries: ["b1"], root: rootB)
            let areaB = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(device.conversationIds(in: areaB) == [Self.chatOfB])

            try await Self.start(device, opener)
            let area = try #require(FDConvDataArea.activeArea)
            try #require(area.conversationsURL.standardizedFileURL.path == rootB.standardizedFileURL.path)
            #expect(device.conversationIds(in: area) == [Self.chatOfB])
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles), "chats in the app: \(device.titlesInApp)")
        }
    }

    @Test(arguments: Opener.allCases) @MainActor
    func `control, the first launch after the update moves every old chat`(opener: Opener) async throws {
        try await SyncedDevice.with("launch-first", oldDatabase: OldAppData.seed) { device in
            try await Self.start(device, opener)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            #expect(device.titlesInApp == OldAppData.chatTitles)
            #expect(ModelManager.shared.cloudModels.value.map(\.objectId) == [OldAppData.modelId])
            #expect(device.oldDatabaseOpenCount > 0)
            let texts = ConversationSessionManager.shared.session(for: Self.newestOldChat).messages.map(\.document)
            #expect(texts.contains("Private message 2"), "in the newest chat: \(texts)")
        }
    }

    @MainActor
    private static func start(_ device: SyncedDevice, _ opener: Opener) async throws {
        let sessions = ConversationSessionManager.shared
        await device.startAgain { if opener == .linkBefore { _ = sessions.session(for: newestOldChat) } }
        if opener != .launch {
            await sessions.session(for: newestOldChat).waitUntilOpen()
            await device.settle()
        }
    }

    // MARK: The Launch Does Not Read It For Nothing

    @Test @MainActor
    func `a launch with nothing left in the old database does not open it, and makes no new chat`() async throws {
        try await SyncedDevice.with("launch-nothing-left", puller: CountingPuller(), oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(device.conversationIds(in: area) == OldAppData.chatIds)

            let modelName = ModelManager.shared.modelName(identifier: OldAppData.modelId)

            let selected = await device.startAgain {
                // The first screen asks for the name of the chat's model.
                _ = ModelManager.shared.modelName(identifier: OldAppData.modelId)
            }
            #expect(device.oldDatabaseOpenCount == 0)
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            #expect(device.titlesInApp == OldAppData.chatTitles)
            #expect(selected == Self.newestOldChat)
            #expect(ModelManager.shared.modelName(identifier: OldAppData.modelId) == modelName)
        }
    }

    @Test @MainActor
    func `the first launch after the update shows the old chats and models before the data area is open`() async throws {
        try await SyncedDevice.with("launch-updated", oldDatabase: OldAppData.seed) { device in
            var titles: [String] = []
            var models: [String] = []
            let selected = await device.startAgain {
                #expect(FDConvDataArea.activeArea == nil)
                titles = device.titlesInApp
                models = ModelManager.shared.cloudModels.value.map(\.objectId)
            }
            #expect(titles == OldAppData.chatTitles)
            #expect(models == [OldAppData.modelId])
            #expect(selected == Self.newestOldChat)
            let chats = try device.conversationIds(in: #require(FDConvDataArea.activeArea))
            #expect(chats == OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `the old database is not opened for what the screen asks right after the data area was opened`() async throws {
        try await SyncedDevice.with("launch-just-opened", puller: CountingPuller(), oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            ConversationManager.prepareDataAreaAtLaunch = {
                _ = try FDConvDataArea.prepare()
                DispatchQueue.main.sync {
                    ConversationManager.shared.scanAll()
                    _ = ModelManager.shared.modelName(identifier: OldAppData.modelId)
                    _ = MCPService.shared.server(with: OldAppData.serverId)
                    ChatTemplateManager.shared.reloadFromStorage()
                }
            }
            await device.startAgain()
            #expect(device.oldDatabaseOpenCount == 0)
            #expect(device.titlesInApp == OldAppData.chatTitles)
        }
    }

    @Test @MainActor
    func `a new chat after Erase All Data does not open the old database`() async throws {
        try await SyncedDevice.with("launch-new-chat", oldDatabase: OldAppData.seed) { device in
            SyncSettings.setSyncEnabled(false)
            _ = try await device.launch()
            try await DataMaintenance.eraseAllData()
            await device.settle()

            await device.startAgain()
            let chat = ConversationManager.shared.createNewConversation()
            await ConversationSessionManager.shared.session(for: chat.id).waitUntilOpen()
            await device.settle()
            #expect(device.oldDatabaseOpenCount == 0)
            let chats = try device.conversationIds(in: #require(FDConvDataArea.activeArea))
            #expect(chats.contains(chat.id.lowercased()))
            #expect(Set(chats).isDisjoint(with: OldAppData.chatIds))
        }
    }

    @Test @MainActor
    func `what is in the old database is there when the data area cannot be opened`() async throws {
        try await SyncedDevice.with("launch-not-opened", oldDatabase: OldAppData.seed) { device in
            FDConvDataArea.directoriesProvider = { throw CocoaError(.fileNoSuchFile) }
            let selected = await device.startAgain()
            try #require(FDConvDataArea.activeArea == nil)
            #expect(device.titlesInApp == OldAppData.chatTitles)
            #expect(ModelManager.shared.cloudModels.value.map(\.objectId) == [OldAppData.modelId])
            #expect(MCPService.shared.servers.value.map(\.id) == [OldAppData.serverId])
            #expect(selected == Self.newestOldChat)
        }
    }

    // MARK: Delete Old Data After An Erase

    @Test @MainActor
    func `after Erase All Data, Delete Old Data does not read the old iCloud history with sync off either`() async throws {
        let puller = CountingPuller()
        try await SyncedDevice.with("erased-then-off", puller: puller, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud && puller.takeCount() > 0)
            try await DataMaintenance.eraseAllData()
            await device.settle()
            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            _ = puller.takeCount()

            let mayDelete = try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
            #expect(puller.takeCount() == 0)
            #expect(mayDelete)
        }
    }

    @Test @MainActor
    func `control, without an erase Delete Old Data reads the old iCloud history with sync off`() async throws {
        let puller = CountingPuller()
        try await SyncedDevice.with("off-not-erased", puller: puller, oldDatabase: OldAppData.seed) { device in
            _ = try await device.launch()
            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            _ = puller.takeCount()

            _ = try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
            #expect(puller.takeCount() > 0)
        }
    }

    // MARK: After Reset And Delete iCloud Data

    @Test @MainActor
    func `the old iCloud history is not read while it cannot be taken over that it was read already`() async throws {
        let puller = CountingPuller()
        try await SyncedDevice.with("history-note", puller: puller) { device in
            let area = try await device.launch()
            let stateURL = MigrationStateStore.fileURL(for: area)
            let recordURL = OldDatabaseRecordStore.fileURL(for: area)
            // What the reset leaves: a new `migration.json`, which cannot be written, and the note for it.
            try FileManager.default.removeItem(at: stateURL)
            try MigrationStateStore.update(at: stateURL) { _ in }
            _ = try OldDatabaseRecordStore.update(at: recordURL) { $0.pulledHistories = ["user-a": 1] }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: stateURL.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stateURL.path) }
            _ = puller.takeCount()

            await device.startAgain()
            #expect(puller.takeCount() == 0)
            #expect(try OldDatabaseRecordStore.read(from: recordURL)?.pulledHistories == ["user-a": 1], "kept for the next launch")
        }
    }

    /// Everything was read, there is nothing in it.
    private final class CountingPuller: LegacyCloudKitPulling {
        private let count = OSAllocatedUnfairLock(initialState: 0)

        func takeCount() -> Int {
            count.withLock { count in
                defer { count = 0 }
                return count
            }
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            count.withLock { $0 += 1 }
            return .completed(LegacyPullDelta())
        }
    }
}
