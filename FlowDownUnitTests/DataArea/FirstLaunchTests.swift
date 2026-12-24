import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing

/// What somebody finds who opens the app for the first time. The list makes conversations of its own here, as in the app.
@Suite(.serialized, .globalAppState)
struct FirstLaunchTests {
    private static let guide = String(localized: "Introduction to FlowDown")

    @Test(arguments: [true, false]) @MainActor
    func `the first launch shows the guide and makes no other conversation`(isSynced: Bool) async throws {
        try await SyncedDevice.with("first-launch-\(isSynced)") { device in
            defer { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }
            SyncSettings.setSyncEnabled(isSynced)
            ConversationManager.shouldShowGuideMessage = true
            let selected = await device.startAgain { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true }
            await device.settle()
            let area = try #require(FDConvDataArea.activeArea)
            try #require((area.kind == .iCloud) == isSynced)
            #expect(device.titlesInApp == [Self.guide])
            #expect(device.conversationIds(in: area).count == 1)
            #expect(selected != nil && selected == ConversationManager.shared.usableConversations.first?.id)
        }
    }

    @Test @MainActor
    func `the first launch after the update from 5.x adds no conversation`() async throws {
        try await SyncedDevice.with("first-launch-old", oldDatabase: OldAppData.seed) { device in
            defer { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }
            let selected = await device.startAgain { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true }
            await device.settle()
            #expect(device.titlesInApp == OldAppData.chatTitles)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            #expect(selected == OldAppData.chatIds[1])
        }
    }

    @Test @MainActor
    func `deleting the last conversation makes one new conversation and selects it`() async throws {
        try await SyncedDevice.with("first-launch-delete") { device in
            defer { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }
            let first = try #require(await device.startAgain())
            let selection = ChatSelection()
            try #require(selection.latestSelection.identifier == first)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
            ConversationManager.shared.deleteConversation(identifier: first)
            await device.settle()
            let left = ConversationManager.shared.usableConversations.map(\.id)
            #expect(left.count == 1 && left != [first])
            #expect(selection.latestSelection.identifier == left.first)
        }
    }

    #if !targetEnvironment(macCatalyst)
        @Test(arguments: [true, false]) @MainActor
        func `with conversations in iCloud the first launch makes at most the guide`(areListedAtOnce: Bool) async throws {
            typealias Launch = UnfinishedListingTests
            try await Launch.withDevice("first-launch-icloud-\(areListedAtOnce)") { device in
                let manager = ConversationManager.shared
                ConversationManager.shouldShowGuideMessage = true
                try await Launch.startProcess(device)
                let listing = try await Launch.listConversations()
                let selection = ChatSelection()
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
                defer { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }
                #expect(manager.conversations.value.isEmpty, "nothing is made before iCloud has listed")
                if !areListedAtOnce { await Launch.arrive(listing, device) }
                let id = try Launch.write("Here", device)
                await Launch.arrive(listing, device)
                #expect(manager.usableConversations.map(\.title) == (areListedAtOnce ? ["Here"] : [Self.guide, "Here"]))
                #expect(selection.latestSelection.identifier == (areListedAtOnce ? id : manager.usableConversations.first?.id))
            }
        }
    #endif
}
