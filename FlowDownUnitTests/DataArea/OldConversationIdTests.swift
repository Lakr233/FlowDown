import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// Ids have capital letters in 5.x and none in 6.0. A conversation of 5.x that is open while the update moves it is the same one
/// before and after, on the app's own main screen.
@Suite(.serialized, .globalAppState)
struct OldConversationIdTests {
    typealias Script = FDConvSessionTests.Script
    typealias Object = RichEditorView.Object

    private static let bread = "AAAA1111-1111-4111-8111-11111111111A"
    private static let soup = "BBBB2222-2222-4222-8222-22222222222B"

    // MARK: What Is Typed

    @Test @MainActor
    func `what is typed in the conversation open since the update is there after another one was open, and after a restart`() async throws {
        try await Self.withFirstLaunch("draft") { screen in
            screen.type("Not sent yet")
            try await screen.tapRow("Soup")
            #expect(screen.composer == "")
            screen.type("Salt?")
            try await screen.tapRow("Bread")
            #expect(screen.composer == "Not sent yet")

            await ConversationManager.shared.saveRichEditorObjectsNow()
            try await Self.start(screen)
            #expect(screen.composer == "Not sent yet")
            try await screen.tapRow("Soup")
            #expect(screen.composer == "Salt?")
        }
    }

    /// Drafts are stored under ids without capitals; a file can still have its own id with them (one a person put there).
    @Test @MainActor
    func `what is typed in a conversation whose file has its id in capitals is there after a restart`() async throws {
        try await Self.withFirstLaunch("capitals") { screen in
            let root = try #require(FDConvDataArea.activeArea).conversationsURL
            let id = Self.bread.lowercased()
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: root))
            let file = ConversationPackage.jsonlURL(package: package)
            let text = try String(contentsOf: file, encoding: .utf8)
            try text.replacingOccurrences(of: "\"\(id)\"", with: "\"\(Self.bread)\"").write(to: file, atomically: true, encoding: .utf8)
            try await Self.start(screen)
            try #require(String(contentsOf: file, encoding: .utf8).contains("\"\(Self.bread)\""))

            screen.type("Not sent yet")
            await ConversationManager.shared.saveRichEditorObjectsNow()
            try await Self.start(screen)
            #expect(screen.composer == "Not sent yet")
            #expect(Self.sessions(of: Self.bread) == 1)
        }
    }

    struct Stored: Sendable, CustomTestStringConvertible {
        let old: String
        let newer: String?
        let shown: String
        var testDescription: String { "\(old) / \(newer ?? "none")" }
    }

    /// `old` is under the id in capitals, `newer` was typed when the app had gone over to the other one.
    @Test(arguments: [
        Stored(old: "Rye?", newer: nil, shown: "Rye?"),
        Stored(old: "Rye?", newer: "", shown: "Rye?"),
        Stored(old: "Rye?", newer: "Rye? Or wheat?", shown: "Rye? Or wheat?"),
        Stored(old: "Rye?", newer: "How much salt?", shown: "Rye?\n\nHow much salt?"),
    ]) @MainActor
    func `a draft that an earlier version stored under the old id is in the composer`(_ stored: Stored) async throws {
        var drafts = [Self.bread: Object(text: stored.old)]
        if let newer = stored.newer { drafts[Self.bread.lowercased()] = Object(text: newer) }
        try await Self.withFirstLaunch("stored", drafts: drafts) { screen in
            #expect(screen.composer == stored.shown)
            try await screen.tapRow("Soup")
            try await screen.tapRow("Bread")
            #expect(screen.composer == stored.shown)
        }
    }

    @Test @MainActor
    func `the attachments of both drafts are kept, and the drafts of other conversations stay as they are`() {
        let photos = (1 ... 3).map { _ in ConvTest.imageAttachment() }
        let waiting = ConversationIndex.placeholderId(forPackagePath: "2026/12/Bread.fdconv")
        let id = UUID().uuidString.lowercased()
        let found = ConversationManager.underLowercaseIds([
            Self.bread: Object(text: "Rye?", attachments: [photos[0], photos[1]]),
            Self.bread.lowercased(): Object(text: "Rye?", attachments: [photos[1], photos[2]], options: [.tools: .bool(true)]),
            waiting: Object(text: "Not here yet"),
            id: Object(text: "New"),
        ])
        #expect(Set(found.keys) == [Self.bread.lowercased(), waiting, id])
        #expect(found[Self.bread.lowercased()]?.text == "Rye?")
        #expect(Set(found[Self.bread.lowercased()]?.attachments.map(\.id) ?? []) == Set(photos.map(\.id)))
        #expect(found[Self.bread.lowercased()]?.attachments.count == 3)
        #expect(found[waiting]?.text == "Not here yet" && found[id]?.text == "New")
    }

    // MARK: One Session, One Row

    @Test @MainActor
    func `the conversation open since the update has one session, and its row is the selected one`() async throws {
        try await Self.withFirstLaunch("session") { screen in
            // Now its row is not the first.
            _ = ConversationManager.shared.createNewConversation { $0.update(\.title, to: "New") }
            try? await ConvTest.waitUntil { screen.rowTitles == ["New", "Bread", "Soup"] && screen.selectedRow == "Bread" }
            #expect(screen.rowTitles == ["New", "Bread", "Soup"])
            #expect(screen.selectedRow == "Bread")

            try await screen.tapRow("Soup")
            try await screen.tapRow("Bread")
            #expect(Self.sessions(of: Self.bread) == 1)
        }
    }

    @Test @MainActor
    func `a link from 5x opens the conversation in the session it has, and selects its row`() async throws {
        try await Self.withFirstLaunch("link") { screen in
            screen.type("Not sent yet")
            try await screen.tapRow("Soup")
            let url = try #require(ConversationLink.url(for: Self.bread))
            #expect(FlowDownLinkRouter.openInApp(url, referencingView: nil))
            try await screen.waitUntilShown("Bread")
            try? await ConvTest.waitUntil { screen.selectedRow == "Bread" }
            #expect(screen.selectedRow == "Bread")
            #expect(screen.composer == "Not sent yet")
            #expect(Self.sessions(of: Self.bread) == 1)
        }
    }

    // MARK: A Running Reply

    @Test @MainActor
    func `a reply that runs in the conversation open since the update is shown after another one was open`() async throws {
        try await Self.withFirstLaunch("reply") { screen in
            let model = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, context: .medium_64k,
                capabilities: [.tool], response_format: .chatCompletions,
            )
            ModelManager.shared.insertCloudModel(model)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            let session = ConversationSessionManager.shared.session(for: try #require(screen.main.chatView.conversationIdentifier))
            let script = Script([.held(
                [Script.chunk(["role": "assistant", "content": "Two"])],
                then: [Script.chunk(["content": " hours."]), Script.chunk([:], finish: "stop"), Script.done],
            )])
            session.engine?.httpClient = script
            defer { script.release() }
            let finished = ConvTest.Flag()
            session.doInfere(modelID: model.id, inputObject: .init(text: "How long?", options: [.tools: .bool(false)])) { finished.value = true }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { screen.messages.last == "Two" }

            try await screen.tapRow("Soup")
            #expect(!screen.main.chatView.editor.quickSettingBar.isTerminateVisible)
            try await screen.tapRow("Bread")
            try? await ConvTest.waitUntil { screen.messages.last == "Two" }
            #expect(screen.messages == ["About Bread", "How long?", "Two"])
            #expect(screen.main.chatView.editor.quickSettingBar.isTerminateVisible)

            script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try? await ConvTest.waitUntil { screen.messages.last == "Two hours." }
            #expect(screen.messages == ["About Bread", "How long?", "Two hours."])
            await screen.device.settle()
        }
    }

    // MARK: The First Launch After the Update

    /// What the app reads when it is started.
    private final class StoredDrafts {
        @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
        var objects: [Conversation.ID: RichEditorView.Object]
    }

    /// The update has been started for the first time, with the newest conversation open, and has moved everything.
    @MainActor
    private static func withFirstLaunch(
        _ label: String, drafts: [Conversation.ID: Object] = [:], _ body: @escaping @MainActor (OpenChatAfterSwitchTests.Screen) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ConversationManager.shared
        let before = manager.temporaryEditorObjects
        defer { manager.temporaryEditorObjects = before }
        try await SyncedDevice.with("old-id-\(label)", oldDatabase: seed) { device in
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            let main = try #require(windows.compactMap { $0.rootViewController as? MainController }.first)
            let screen = OpenChatAfterSwitchTests.Screen(main: main, device: device)
            manager.temporaryEditorObjects = drafts
            await manager.saveRichEditorObjectsNow()
            try await start(screen)
            try await body(screen)
        }
    }

    /// The drafts are read, then the first screen opens the newest conversation: before anything is moved, or, when everything
    /// was moved by an earlier start, once the conversations are listed.
    @MainActor
    private static func start(_ screen: OpenChatAfterSwitchTests.Screen) async throws {
        let listed = await screen.device.startAgain {
            ConversationManager.shared.temporaryEditorObjects = ConversationManager.underLowercaseIds(StoredDrafts().objects)
            ChatSelection.shared.select(ConversationManager.shared.usableConversations.first?.id)
        }
        if ChatSelection.shared.latestSelection == .none { ChatSelection.shared.select(listed) }
        try await screen.waitUntilShown("Bread")
    }

    @MainActor
    private static func sessions(of id: Conversation.ID) -> Int {
        ConversationSessionManager.shared.cachedSessions.count { $0.id.lowercased() == id.lowercased() }
    }

    private static func seed(_ seeder: SQLiteTestSeeder) throws {
        for (index, (id, title)) in [(bread, "Bread"), (soup, "Soup")].enumerated() {
            let date = OldAppData.date.addingTimeInterval(Double(-index) * 100)
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title)
                $0.update(\.shouldAutoRename, to: false)
                $0.update(\.creation, to: date)
            }
            _ = try seeder.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "About \(title)")
                $0.update(\.creation, to: date.addingTimeInterval(1))
            }
        }
    }
}

private extension OpenChatAfterSwitchTests.Screen {
    private var list: ConversationSelectionView { main.sidebar.conversationSelectionView }

    var rowTitles: [String] { list.dataSource.snapshot().itemIdentifiers.map(title) }
    var selectedRow: String? { list.tableView.indexPathForSelectedRow.flatMap(list.dataSource.itemIdentifier).map(title) }

    private func title(_ id: Conversation.ID) -> String { ConversationManager.shared.conversation(identifier: id)?.title ?? "none" }

    func tapRow(_ title: String) async throws {
        try await ConvTest.waitUntil { self.rowTitles.contains(title) }
        let id = try #require(list.dataSource.snapshot().itemIdentifiers.first { self.title($0) == title })
        list.tableView(list.tableView, didSelectRowAt: try #require(list.dataSource.indexPath(for: id)))
        try await waitUntilShown(title)
    }

    func waitUntilShown(_ title: String) async throws {
        try await ConvTest.waitUntil {
            self.main.chatView.conversationIdentifier.map(self.title) == title && self.messages.first == "About \(title)"
        }
    }
}
