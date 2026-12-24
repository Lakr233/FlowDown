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

    @Test(arguments: [false, true]) @MainActor
    func `the open conversation stays where it was read when iCloud Sync is switched`(turnsOn: Bool) async throws {
        let messages = (1 ... 40).map { "Message \($0)." + String(repeating: " Flour, water and salt.", count: 12) }
        try await Self.withScreen("reading", turnsOn: turnsOn, origin: .madeHere, messages: messages) { screen in
            try screen.scroll(toMessage: 20)
            await screen.nextFrames()
            let before = try #require(screen.top)
            try await screen.switchSync(on: turnsOn)
            try? await ConvTest.waitUntil { screen.top?.text == before.text }
            await screen.nextFrames()
            let after = try #require(screen.top)
            #expect(after.text.prefix(12) == before.text.prefix(12))
            #expect(abs(after.y - before.y) < 1, "moved from \(before.y) to \(after.y)")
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
    final class Screen {
        let main: MainController
        let device: SyncedDevice

        init(main: MainController, device: SyncedDevice) {
            self.main = main
            self.device = device
        }

        func open(_ origin: Origin, messages: [String]) async throws {
            var id: Conversation.ID?
            switch origin {
            case .madeHere:
                _ = try await device.launch()
                id = try await make(messages)
                ChatSelection.shared.select(id)
            case .openSinceTheUpdate:
                // The first screen opens it before anything is moved.
                await device.startAgain {
                    id = ConversationManager.shared.usableConversations.first?.id
                    ChatSelection.shared.select(id)
                }
            }
            try #require(id != nil)
            try await ConvTest.waitUntil { self.main.chatView.conversationIdentifier == id && self.messages.last == messages.last }
            type("Not sent yet")
        }

        func type(_ text: String) {
            let input = main.chatView.editor.inputEditor
            input.textView.text = text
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

        /// The first message that is not above the screen, and where it is.
        var top: (text: String, y: CGFloat)? {
            for row in rows {
                let frame = row.view.convert(row.view.bounds, to: main.view)
                if frame.maxY > 0 { return (row.text, frame.minY) }
            }
            return nil
        }

        /// Dragged there: its middle is at the top of the screen.
        func scroll(toMessage number: Int) throws {
            let list = try #require(list)
            let index = try #require(list.entries.firstIndex { Self.text(of: $0)?.hasPrefix("Message \(number).") == true })
            list.scrollViewWillBeginDragging(list.listView)
            list.listView.scrollToRow(at: index, at: .top, animated: false)
            let offset = list.listView.contentOffset
            list.listView.setContentOffset(CGPoint(x: offset.x, y: list.listView.rectForRow(at: index).midY), animated: false)
            list.scrollViewDidEndDragging(list.listView, willDecelerate: false)
        }

        func nextFrames() async { try? await Task.sleep(for: .milliseconds(600)) }
    }
}
