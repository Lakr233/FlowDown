@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
@testable import Storage
import Testing
import UIKit

/// What the app's main screen shows of the open conversation when iCloud Sync is switched.
@Suite(.serialized, .globalAppState)
struct OpenChatAfterSwitchTests {
    enum Origin: CaseIterable, Sendable {
        case madeHere
        /// From 5.x, whose ids have capital letters, and open since before the update moved it.
        case openSinceTheUpdate
    }

    private static let oldId = "AAAA1111-1111-4111-8111-11111111111A"

    @Test(arguments: [false, true], Origin.allCases) @MainActor
    func `the open conversation shows its messages and its draft after iCloud Sync is switched`(turnsOn: Bool, origin: Origin) async throws {
        try await Self.withScreen("\(origin)", turnsOn: turnsOn, origin: origin, messages: ["Question", "Answer"]) { screen in
            try await screen.switchSync(on: turnsOn)
            try? await ConvTest.waitUntil { screen.messages == ["Question", "Answer"] }
            #expect(screen.messages == ["Question", "Answer"])
            #expect(screen.composer == "Not sent yet")
        }
    }

    // MARK: The Screen

    @MainActor
    private static func withScreen(
        _ label: String, turnsOn: Bool, origin: Origin, messages: [String], _ body: @escaping @MainActor (Screen) async throws -> Void,
    ) async throws {
        let seed: (SQLiteTestSeeder) throws -> Void = { try Self.seed($0, messages: messages) }
        try await SyncedDevice.with("open-\(label)-\(turnsOn)", oldDatabase: origin == .madeHere ? nil : seed) { device in
            SyncSettings.setSyncEnabled(!turnsOn)
            // The app's own screen: with a second one, its empty composer would store its draft over what is typed here.
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            let main = try #require(windows.compactMap { $0.rootViewController as? MainController }.first)
            let screen = Screen(main: main, device: device)
            try await screen.open(origin, messages: messages)
            try await body(screen)
        }
    }

    private static func seed(_ seeder: SQLiteTestSeeder, messages: [String]) throws {
        _ = try seeder.conversationMake {
            $0.update(\.objectId, to: oldId)
            $0.update(\.title, to: "Bread")
            $0.update(\.shouldAutoRename, to: false)
            $0.update(\.creation, to: OldAppData.date)
        }
        for (index, text) in messages.enumerated() {
            _ = try seeder.makeMessage(with: oldId) {
                $0.update(\.role, to: index.isMultiple(of: 2) ? .user : .assistant)
                $0.update(\.document, to: text)
                $0.update(\.creation, to: OldAppData.date.addingTimeInterval(Double(index + 1)))
            }
        }
    }

    @MainActor
    private final class Screen {
        let main: MainController
        let device: SyncedDevice

        init(main: MainController, device: SyncedDevice) {
            self.main = main
            self.device = device
        }

        func open(_ origin: Origin, messages: [String]) async throws {
            let id: Conversation.ID
            switch origin {
            case .madeHere:
                _ = try await device.launch()
                id = try await make(messages)
                ChatSelection.shared.select(id)
            case .openSinceTheUpdate:
                // The first screen opens it before anything is moved.
                await device.startAgain { ChatSelection.shared.select(ConversationManager.shared.usableConversations.first?.id) }
                id = OpenChatAfterSwitchTests.oldId
            }
            try await ConvTest.waitUntil { self.main.chatView.conversationIdentifier == id && self.messages.last == messages.last }
            let input = main.chatView.editor.inputEditor
            input.textView.text = "Not sent yet"
            input.textViewDidChange(input.textView)
        }

        private func make(_ messages: [String]) async throws -> Conversation.ID {
            let id = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: "Bread")
                $0.update(\.shouldAutoRename, to: false)
            }.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            for (index, text) in messages.enumerated() {
                ConvTest.append(session, index.isMultiple(of: 2) ? .user : .assistant, text)
            }
            session.save()
            session.notifyMessagesDidChange()
            await device.settle()
            return id
        }

        func switchSync(on turnsOn: Bool) async throws {
            let area = try await device.setSync(turnsOn)
            try #require(area.kind == (turnsOn ? .iCloud : .local))
        }

        /// The list in the window, not one the chat view only keeps.
        private var list: MessageListView? {
            main.chatView.subviews.compactMap { $0 as? MessageListView }.first { !$0.isHidden && $0.alpha == 1 && $0.window != nil }
        }

        private var rows: [(text: String, view: UIView)] {
            guard let list else { return [] }
            var rows: [(text: String, view: UIView)] = []
            for entry in list.entries {
                guard let text = Self.text(of: entry), let view = list.listView.rowView(for: entry.id) else { continue }
                rows.append((text, view))
            }
            return rows
        }

        private static func text(of entry: MessageListView.Entry) -> String? {
            switch entry {
            case let .userContent(_, message, _): message.content
            case let .aiContent(_, message, _): message.content
            default: nil
            }
        }

        var messages: [String] { rows.map(\.text) }
        var composer: String { main.chatView.editor.inputEditor.textView.text ?? "" }
    }
}
