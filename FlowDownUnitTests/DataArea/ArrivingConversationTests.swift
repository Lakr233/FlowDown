@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// What is typed and renamed while a conversation still downloads.
@Suite(.serialized, .globalAppState)
struct ArrivingConversationTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = FDConvSessionTests.Call
    typealias Streaming = FDConvStreamingTests
    typealias F = DataAreaFixtures

    @MainActor
    static func nextMainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Waits until the store has written, or given up on, what it was handed, and has read its file again if it had to.
    @MainActor
    static func quiet(_ store: FDConvStore) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(15)) { !store.hasAsyncWritesInFlight }
        for _ in 0 ..< 3 {
            try await DataAreaQueue.conversation(store.conversationId).perform {}
            await nextMainTurn()
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    // MARK: A Conversation Still Downloading

    /// A conversation in iCloud that this device has never had, and one that is here, in the app's list.
    @MainActor
    struct Pending {
        /// The temporary id the list shows it under, and its own.
        let id: Conversation.ID
        let realId: Conversation.ID
        let hereId: Conversation.ID
        /// Its package arrives: the reconciler replaces the temporary row with the conversation.
        let arrive: @MainActor () async throws -> Void
    }

    @MainActor
    static func withPending(_ label: String, _ body: @MainActor (Pending) async throws -> Void) async throws {
        let manager = ConversationManager.shared
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
        let root = area.conversationsURL
        let originalSource = FDConvSession.packageRootSource
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        let originalGuide = ConversationManager.shouldShowGuideMessage
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        ConversationManager.shouldShowGuideMessage = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        await manager.files.resetAndStopReconciler()
        manager.scanAll()
        defer {
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
            FDConvSession.packageRootSource = originalSource
            manager.files.activeReconciler?.stopAndWait()
            manager.files.reset()
            ChatSelection.shared.select(.none)
            ConversationManager.shouldShowGuideMessage = originalGuide
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            manager.scanAll()
        }

        @Sendable func disk() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: root, deletedURL: area.deletedURL) }
        @MainActor func settle() async {
            await manager.files.activeReconciler?.drain()
            await nextMainTurn()
        }
        let realId = F.newId(), hereId = F.newId()
        let hereMs = F.creationMs + 60000
        try ConversationIndexTests.writeConversation(id: hereId, title: "Here", messages: [("h1", "user", "here")], creationMs: hereMs, root: root)
        let package = ConversationPackage.packageURL(root: root, conversationId: realId, creationMilliseconds: F.creationMs)
        let placeholder = try F.placeholder(for: package)
        let scanner = ConversationIndexTests.FakeScanner(disk())
        ConversationManager.makePackageScanner = { _ in scanner }
        ConversationManager.listConversationFilesAtLaunch()
        await manager.conversationFilesListed()
        await settle()
        let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
        let key = ConversationIndex.placeholderId(forPackagePath: path).lowercased()
        let pendingId = try #require(manager.conversations.value.keys.first { $0.lowercased() == key }, "listed under its temporary id")
        #expect(manager.isConversationDownloading(pendingId) && manager.conversations.value[hereId] != nil)

        let pending = Pending(id: pendingId, realId: realId, hereId: hereId) {
            try ConversationIndexTests.writeConversation(
                id: realId, title: "Arrived", messages: [("u1", "user", "question"), ("a1", "assistant", "answer")], creationMs: F.creationMs, root: root,
            )
            try FileManager.default.removeItem(at: placeholder)
            for _ in 0 ..< 2 {
                scanner.push(disk())
                await settle()
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value[realId] != nil && manager.conversations.value[pendingId] == nil }
        }
        defer {
            for id in [pendingId, realId, hereId] {
                manager.setRichEditorObject(identifier: id, nil)
                ConversationDataAreaSessionTests.close(id)
            }
        }
        try await body(pending)
        for id in [realId, hereId] {
            ConversationDataAreaSessionTests.close(id)
            try await DataAreaQueue.conversation(id).perform {}
        }
        await manager.files.resetAndStopReconciler()
    }

    @Test(arguments: [true, false]) @MainActor
    func `a draft written while a conversation downloads is there when it arrives`(isOpen: Bool) async throws {
        try await Self.withPending("draft") { pending in
            let manager = ConversationManager.shared
            ChatSelection.shared.select(isOpen ? pending.id : pending.hereId)
            await Self.nextMainTurn()
            manager.setRichEditorObject(identifier: pending.id, .init(text: "hello"))
            manager.setRichEditorObject(identifier: pending.hereId, .init(text: "control"))
            try await pending.arrive()
            #expect(ChatSelection.shared.latestSelection.identifier == (isOpen ? pending.realId : pending.hereId))
            let draft = manager.getRichEditorObject(identifier: pending.realId)?.text
            let left = manager.getRichEditorObject(identifier: pending.id)?.text
            FDConv.report("draft while downloading (open: \(isOpen)): own id \(draft ?? "nil"), temporary id \(left ?? "nil")")
            #expect(draft == "hello", "under its own id: \(draft ?? "nil"); under the temporary id: \(left ?? "nil")")
            #expect(manager.getRichEditorObject(identifier: pending.hereId)?.text == "control", "control: the draft of a conversation that was here stays")
        }
    }

    /// The list beside the chat, with the row it has selected.
    @MainActor
    static func withSidebar(_ body: @MainActor (_ sidebar: ConversationSelectionView, _ selected: @escaping @MainActor () -> String?) async throws -> Void) async throws {
        let sidebar = ConversationSelectionView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        window.addSubview(sidebar)
        sidebar.frame = window.bounds
        window.isHidden = false
        defer { window.isHidden = true }
        sidebar.layoutIfNeeded()
        try await body(sidebar) { sidebar.tableView.indexPathForSelectedRow.flatMap { sidebar.dataSource.itemIdentifier(for: $0) } }
    }

    @Test(arguments: [true, false]) @MainActor
    func `the open conversation stays open when the whole list is made again as it arrives`(hasArrived: Bool) async throws {
        try await Self.withPending("sidebar") { pending in
            let manager = ConversationManager.shared
            let path = try #require(ConversationIndex.packagePath(fromPlaceholderId: pending.id))
            let arrived = ConversationIndexEntry(id: pending.realId, packagePath: path, createdMs: F.creationMs, title: "Arrived", isDownloaded: true)
            let others = try #require(manager.files.activeReconciler).entriesWithPackage().filter { $0.id == pending.hereId }
            #expect(others.count == 1)
            try await Self.withSidebar { sidebar, selected in
                ChatSelection.shared.select(pending.id)
                try await ConvTest.waitUntil(timeout: .seconds(60)) { selected() == pending.id }
                manager.applyIndexUpdate(entries: (hasArrived ? [arrived] : []) + others, pendingEdits: [])
                try await ConvTest.waitUntil(timeout: .seconds(60)) {
                    sidebar.dataSource.indexPath(for: pending.id) == nil && selected() == ChatSelection.shared.latestSelection.identifier
                }
                #expect(selected() == (hasArrived ? pending.realId : pending.hereId), "one that is gone gives way to the first")
            }
        }
    }

    @Test @MainActor
    func `a conversation opened just after the open one disappeared stays open`() async throws {
        try await Self.withPending("newer choice") { pending in
            try await Self.withSidebar { _, selected in
                ChatSelection.shared.select(pending.hereId)
                try await ConvTest.waitUntil(timeout: .seconds(60)) { selected() == pending.hereId }
                let gone = F.newId()
                let isOpened = DataAreaNotes<Bool>()
                let watching = ChatSelection.shared.selection.filter { $0.identifier == gone }.first().sink { _ in
                    DispatchQueue.main.async {
                        // The main thread is busy until the sidebar's wait is over, so its turn comes before the news of this choice.
                        Thread.sleep(forTimeInterval: 0.1)
                        ChatSelection.shared.select(pending.id)
                        isOpened.add(true)
                    }
                }
                defer { watching.cancel() }
                ChatSelection.shared.select(gone)
                try await ConvTest.waitUntil(timeout: .seconds(60)) { !isOpened.all.isEmpty && selected() == ChatSelection.shared.latestSelection.identifier }
                #expect(ChatSelection.shared.latestSelection.identifier == pending.id)
            }
        }
    }

    @Test @MainActor
    func `a draft written while a conversation downloads waits while the conversation has one of its own`() async throws {
        try await Self.withPending("two drafts") { pending in
            let manager = ConversationManager.shared
            ChatSelection.shared.select(pending.hereId)
            manager.setRichEditorObject(identifier: pending.realId, .init(text: "its own"))
            manager.setRichEditorObject(identifier: pending.id, .init(text: "typed since"))
            try await pending.arrive()
            #expect(manager.getRichEditorObject(identifier: pending.realId)?.text == "its own")
            #expect(manager.getRichEditorObject(identifier: pending.id)?.text == "typed since")

            manager.setRichEditorObject(identifier: pending.realId, .init())
            manager.applyIndexUpdate(ConversationIndexChangeSet())
            #expect(manager.getRichEditorObject(identifier: pending.realId)?.text == "typed since")
            #expect(manager.getRichEditorObject(identifier: pending.id) == nil)
        }
    }

    @Test @MainActor
    func `a key typed just as the conversation arrives is in the composer and leaves no second draft`() async throws {
        try await Self.withPending("last key") { pending in
            let manager = ConversationManager.shared
            let main = MainController()
            main.hasScheduledWelcome = true
            try await withAsyncWindow(root: main) { _, _ in
                let input = main.chatView.editor.inputEditor
                func type(_ text: String) {
                    input.textView.text = text
                    input.textViewDidChange(input.textView)
                }
                ChatSelection.shared.select(pending.id)
                try await ConvTest.waitUntil(timeout: .seconds(60)) { main.chatView.conversationIdentifier == pending.id }
                type("Buy mil")
                // The list is published after the draft was moved, and before the composer follows the selection.
                var ownWhenTyped: String?
                let subscription = manager.conversations.sink { list in
                    guard ownWhenTyped == nil, list[pending.realId] != nil, main.chatView.conversationIdentifier == pending.id else { return }
                    ownWhenTyped = manager.getRichEditorObject(identifier: pending.realId)?.text ?? ""
                    type("Buy milk")
                }
                try await pending.arrive()
                try await ConvTest.waitUntil(timeout: .seconds(60)) { main.chatView.conversationIdentifier == pending.realId }
                withExtendedLifetime(subscription) {}
                #expect(ownWhenTyped == "Buy mil", "control: the key came after the draft was moved")
                #expect(input.textView.text == "Buy milk", "the composer holds \"\(input.textView.text ?? "")\"")
                #expect(manager.getRichEditorObject(identifier: pending.realId)?.text == "Buy milk")
                #expect(manager.getRichEditorObject(identifier: pending.id) == nil)
            }
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `a draft that goes on from the conversation's own replaces it only with all of its attachments`(hasAttachment: Bool) async throws {
        try await Self.withPending("longer draft") { pending in
            let manager = ConversationManager.shared
            let note = RichEditorView.Object.Attachment(type: .text, name: "note.txt", textRepresentation: "note")
            ChatSelection.shared.select(pending.hereId)
            manager.setRichEditorObject(identifier: pending.realId, .init(text: "Read this", attachments: [note]))
            manager.setRichEditorObject(identifier: pending.id, .init(text: "Read this today", attachments: hasAttachment ? [note] : []))
            try await pending.arrive()
            let own = manager.getRichEditorObject(identifier: pending.realId)
            #expect(own?.text == (hasAttachment ? "Read this today" : "Read this") && own?.attachments == [note])
            #expect(manager.getRichEditorObject(identifier: pending.id)?.text == (hasAttachment ? nil : "Read this today"))
        }
    }

    @Test @MainActor
    func `text typed while a conversation downloads is not lost behind the composer once its own draft was sent`() async throws {
        try await Self.withPending("behind the composer") { pending in
            let manager = ConversationManager.shared
            manager.setRichEditorObject(identifier: pending.realId, .init(text: "First"))
            let main = MainController()
            main.hasScheduledWelcome = true
            try await withAsyncWindow(root: main) { _, _ in
                let editor = main.chatView.editor
                let input = editor.inputEditor
                func open(_ id: Conversation.ID) async throws {
                    ChatSelection.shared.select(id)
                    try await ConvTest.waitUntil(timeout: .seconds(60)) { main.chatView.conversationIdentifier == id }
                }
                try await open(pending.id)
                input.textView.text = "Second"
                input.textViewDidChange(input.textView)
                try await pending.arrive()
                try await ConvTest.waitUntil(timeout: .seconds(60)) { main.chatView.conversationIdentifier == pending.realId }
                #expect(input.textView.text == "First", "the conversation's own draft stays")

                // "First" is sent: the composer empties, the index takes the message, and the model list changes.
                editor.resetValues()
                manager.applyIndexUpdate(ConversationIndexChangeSet())
                editor.updateModelinfoFile()
                #expect(input.textView.text == "", "nothing appears in an open composer")

                try await open(pending.hereId)
                try await open(pending.realId)
                #expect(input.textView.text == "Second", "the composer holds \"\(input.textView.text ?? "")\"")
                #expect(manager.getRichEditorObject(identifier: pending.id) == nil)
            }
        }
    }

    /// The app's main screen with a conversation open, its composer typed into, while the other's package arrives.
    @MainActor
    static func typeWhileArriving(_ name: String, inPending: Bool) async throws {
        try await withPending("typing") { pending in
            let main = MainController()
            main.hasScheduledWelcome = true
            try await withAsyncWindow(root: main) { _, _ in
                let open = inPending ? pending.id : pending.hereId
                ChatSelection.shared.select(open)
                try await ConvTest.waitUntil(timeout: .seconds(10)) { main.chatView.conversationIdentifier == open }
                let input = main.chatView.editor.inputEditor
                input.textView.text = "Buy milk"
                input.textViewDidChange(input.textView)
                #expect(ConversationManager.shared.getRichEditorObject(identifier: open)?.text == "Buy milk", "what is typed is kept as the draft")

                try await pending.arrive()
                let shown = inPending ? pending.realId : pending.hereId
                try await ConvTest.waitUntil(timeout: .seconds(10)) { main.chatView.conversationIdentifier == shown }
                await nextMainTurn()
                let text = input.textView.text ?? ""
                FDConv.report("\(name): the composer holds \"\(text)\"")
                #expect(text == "Buy milk", "the composer holds \"\(text)\"")
            }
        }
    }

    @Test @MainActor
    func `text typed in a conversation that is still downloading stays in the composer when it arrives`() async throws {
        try await Self.typeWhileArriving("typing while it downloads", inPending: true)
    }

    @Test @MainActor
    func `control: text typed in a conversation that is here stays in the composer when another arrives`() async throws {
        try await Self.typeWhileArriving("control, typing", inPending: false)
    }

    /// The photo's data comes only after the conversation it was dropped in has arrived and has its own id.
    @Test(arguments: [true, false]) @MainActor
    func `a photo dropped while a conversation downloads is in its composer when both have arrived`(staysOpen: Bool) async throws {
        try await Self.withPending("photo") { pending in
            let manager = ConversationManager.shared
            let main = MainController()
            main.hasScheduledWelcome = true
            try await withAsyncWindow(root: main) { _, _ in
                @MainActor func open(_ id: Conversation.ID) async throws {
                    ChatSelection.shared.select(id)
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { main.chatView.conversationIdentifier == id }
                    await Self.nextMainTurn()
                }
                try await open(pending.id)
                let editor = main.chatView.editor
                let photo = UnsentContentTests.LateItem()
                try await UnsentContentTests.drop([photo], in: editor)
                if !staysOpen { try await open(pending.hereId) }

                try await pending.arrive()
                if staysOpen {
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { main.chatView.conversationIdentifier == pending.realId }
                    await Self.nextMainTurn()
                    #expect(editor.attachmentsBar.loadingIDs.count == 1, "the photo still loads in the conversation that arrived")
                }
                try photo.arrive(#require(ModelManager.testImage.pngData()))
                try? await ConvTest.waitUntil(timeout: .seconds(10)) {
                    !editor.attachmentsBar.attachments.isEmpty || manager.getRichEditorObject(identifier: pending.realId)?.attachments.isEmpty == false
                }
                await editor.importQueue.waitUntilIdle()
                await Self.nextMainTurn()
                if !staysOpen {
                    #expect(editor.attachmentsBar.attachments.isEmpty, "the photo is in the other conversation")
                    try await open(pending.realId)
                }
                #expect(editor.attachmentsBar.attachments.count == 1)
                #expect(editor.attachmentsBar.loadingIDs.isEmpty)
            }
        }
    }

    @Test @MainActor
    func `a rename confirmed just after a conversation arrived is applied`() async throws {
        try await Self.withPending("rename") { pending in
            let manager = ConversationManager.shared
            try await pending.arrive()
            // The rename dialog was opened before, on the temporary id (`MenuHost+Conversations`).
            manager.editConversation(identifier: pending.id) { $0.update(\.title, to: "My name") }
            await Self.nextMainTurn()
            let title = manager.conversations.value[pending.realId]?.title
            FDConv.report("rename after arrival: \(title ?? "nil")")
            #expect(title == "My name", "the title is \(title ?? "nil")")
            manager.editConversation(identifier: pending.realId) { $0.update(\.title, to: "Control") }
            await Self.nextMainTurn()
            #expect(manager.conversations.value[pending.realId]?.title == "Control", "control: a rename under its own id is applied")
        }
    }
}
