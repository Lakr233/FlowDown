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
            #expect(Set(device.conversationIds(in: area)).isDisjoint(with: OldAppData.chatIds))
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
}
