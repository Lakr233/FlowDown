@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The highlighted row is the chat that is open, also after the chat that was open went away. On the app's own screen, whose
/// list makes conversations of its own here, as in the app.
@Suite(.serialized, .globalAppState)
struct OpenChatRowTests {
    typealias Erase = EraseInBackgroundTests

    private static let guide = String(localized: "Introduction to FlowDown")

    @Test(arguments: [true, false]) @MainActor
    func `after everything is erased the guide is open, also while the rest still goes`(isSynced: Bool) async throws {
        try await Erase.withChats(6, "row", isSynced: isSynced) { device, _, old in
            let screen = try Screen()
            defer { screen.end() }
            try await screen.open(#require(old.packages.keys.first))
            let hold = Erase.Hold(at: old, after: 2)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            await screen.expectRowIsOpen(Self.guide, "while the rest goes")

            hold.end()
            try await erase.value
            await device.settle()
            await screen.expectRowIsOpen(Self.guide, "at the end")
            #expect(device.titlesInApp == [Self.guide])
        }
    }

    enum Closed: CaseIterable, Sendable { case beforeTheChatsGo, halfway }

    @Test(arguments: Closed.allCases) @MainActor
    func `after an erase that goes on at the next launch the chat that is there is open`(_ closed: Closed) async throws {
        try await Erase.withChats(8, "row-closed-\(closed)", isSynced: true) { device, area, old in
            let screen = try Screen()
            defer { screen.end() }
            try await screen.open(#require(old.packages.keys.first))
            let models = area.modelsURL.path
            let hold = closed == .halfway ? Erase.Hold(at: old, after: 4)
                : Erase.Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            if closed == .halfway { try await ConvTest.waitUntil { device.titlesInApp == [Self.guide] } }
            let disk = try Erase.Disk(of: device)
            hold.end()
            try await erase.value

            await device.startAgain { disk.putBack() }
            try disk.check()
            await device.settle()
            await screen.expectRowIsOpen(closed == .halfway ? Self.guide : nil)
            #expect(device.titlesInApp.count == 1)
        }
    }

    @Test @MainActor
    func `when some chats could not be erased a chat is open`() async throws {
        try await Erase.withChats(6, "row-failed", isSynced: false) { device, _, old in
            let screen = try Screen()
            defer { screen.end() }
            try await screen.open(#require(old.packages.keys.first))
            defer { Erase.setLocked(false, old.packages) }
            Erase.setLocked(true, old.packages)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            await device.settle()
            await screen.expectRowIsOpen()
        }
    }

    @Test @MainActor
    func `with another iCloud account, and back, a chat is open`() async throws {
        try await Erase.withChats(3, "row-account", isSynced: true) { device, area, old in
            let screen = try Screen()
            defer { screen.end() }
            try await screen.open(#require(old.packages.keys.first))
            let accountA = device.account.withLock { $0 }
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud && other.identity != area.identity)
            await screen.expectRowIsOpen(nil, "nothing is there")
            #expect(device.titlesInApp.count == 1)

            _ = try await device.changeAccount(container: accountA.container, token: accountA.token)
            await screen.expectRowIsOpen(nil, "back")
            #expect(device.titlesInApp.count == old.count)
        }
    }

    @Test @MainActor
    func `turning sync off and on leaves the open chat open`() async throws {
        try await Erase.withChats(3, "row-sync", isSynced: true) { device, _, old in
            let screen = try Screen()
            defer { screen.end() }
            // Not the first row.
            let id = try #require(ConversationManager.shared.usableConversations.last?.id)
            try #require(old.packages[id] != nil && id != ConversationManager.shared.usableConversations.first?.id)
            try await screen.open(id)
            for isOn in [false, true] {
                _ = try await device.setSync(isOn)
                await screen.expectRowIsOpen(nil, "sync \(isOn)")
                #expect(screen.openId == id)
            }
        }
    }

    @Test @MainActor
    func `after the data in iCloud is deleted a chat is open`() async throws {
        try await Erase.withChats(3, "row-icloud", isSynced: true) { device, _, old in
            let screen = try Screen()
            defer { screen.end() }
            try await screen.open(#require(old.packages.keys.first))
            try await DataMaintenance.deleteICloudData()
            await device.settle()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            await screen.expectRowIsOpen()
        }
    }

    // MARK: The Screen

    /// Until `end()` its list makes a conversation when none is left.
    @MainActor
    private struct Screen {
        let main: MainController

        init() throws {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            main = try #require(windows.compactMap { $0.rootViewController as? MainController }.first)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
        }

        func end() { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }

        var openId: Conversation.ID? { main.chatView.conversationIdentifier }

        private var highlighted: [Conversation.ID] {
            let list = main.sidebar.conversationSelectionView
            return (list.tableView.indexPathsForSelectedRows ?? []).compactMap { list.dataSource.itemIdentifier(for: $0) }
        }

        func open(_ id: Conversation.ID) async throws {
            ChatSelection.shared.select(id)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { openId == id && highlighted == [id] }
        }

        func expectRowIsOpen(_ title: String? = nil, _ comment: Comment = "", sourceLocation: SourceLocation = #_sourceLocation) async {
            func isRowOpen() -> Bool {
                guard let openId, highlighted == [openId], let chat = ConversationManager.shared.conversation(identifier: openId) else { return false }
                return title == nil || chat.title == title
            }
            try? await ConvTest.waitUntil(timeout: .seconds(10), isRowOpen)
            // Nothing takes it away a moment later.
            try? await Task.sleep(for: .milliseconds(300))
            let titles = ([openId] + highlighted).map { ConversationManager.shared.conversation(identifier: $0)?.title ?? "none" }
            #expect(isRowOpen(), "\(comment): open and highlighted are \(titles)", sourceLocation: sourceLocation)
        }
    }
}
