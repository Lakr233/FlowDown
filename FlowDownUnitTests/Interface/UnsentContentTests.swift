import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import UniformTypeIdentifiers

/// What was not sent or saved yet: a photo that arrives late, the template editor, Redo (Edit).
@Suite(.serialized, .globalAppState)
struct UnsentContentTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias F = DataAreaFixtures

    // MARK: A Photo That Arrives Late

    /// A dropped photo whose data is not there yet, as one still in iCloud.
    final class LatePhoto: @unchecked Sendable {
        let provider = NSItemProvider()
        private let lock = NSLock()
        private var deliver: ((Data?, (any Error)?) -> Void)?

        init() {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { [weak self] completion in
                self?.lock.withLock { self?.deliver = completion }
                return nil
            }
        }

        var isAskedFor: Bool { lock.withLock { deliver != nil } }
        func arrive(_ data: Data) { lock.withLock { deliver }?(data, nil) }
    }

    @MainActor
    private final class DropSession: NSObject, UIDropSession {
        let items: [UIDragItem]
        let localDragSession: (any UIDragSession)? = nil
        let allowsMoveOperation = true
        let isRestrictedToDraggingApplication = false
        var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .default
        nonisolated let progress = Progress(totalUnitCount: 1)

        init(items: [UIDragItem]) {
            self.items = items
            super.init()
        }

        func location(in _: UIView) -> CGPoint { .zero }

        func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
            items.contains { item in typeIdentifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) } }
        }

        func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
            items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) }
        }

        func loadObjects(ofClass _: any NSItemProviderReading.Type, completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress {
            completion([])
            return progress
        }
    }

    enum Way: String { case leaves, stays, comesBack }

    /// The app's main screen: a photo is dropped in conversation A, and its data arrives after the person did `way`.
    @MainActor
    static func dropLatePhoto(_ way: Way) async throws {
        try await AppDataArea.withArea("photo") { area in
            let manager = ConversationManager.shared
            let a = F.newId(), b = F.newId()
            for (id, title, ms) in [(a, "A", F.creationMs), (b, "B", F.creationMs + 60000)] {
                try ConversationIndexTests.writeConversation(id: id, title: title, messages: [("u1", "user", "question"), ("a1", "assistant", "answer")], creationMs: ms, root: area.conversationsURL)
            }
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { manager.conversations.value[a] != nil && manager.conversations.value[b] != nil }
            defer {
                for id in [a, b] {
                    manager.setRichEditorObject(identifier: id, nil)
                    ConversationDataAreaSessionTests.close(id)
                }
            }
            let main = MainController()
            main.hasScheduledWelcome = true
            try await withAsyncWindow(root: main) { _, _ in
                let editor = main.chatView.editor
                @MainActor func open(_ id: String) async throws {
                    ChatSelection.shared.select(id)
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { main.chatView.conversationIdentifier == id }
                    await AppDataArea.mainTurns()
                }
                @MainActor func draft(_ id: String) -> Int { manager.getRichEditorObject(identifier: id)?.attachments.count ?? 0 }

                try await open(a)
                let photo = LatePhoto()
                editor.dropInteraction(UIDropInteraction(delegate: editor), performDrop: DropSession(items: [UIDragItem(itemProvider: photo.provider)]))
                try await ConvTest.waitUntil(timeout: .seconds(10)) { photo.isAskedFor }
                if way != .stays { try await open(b) }
                if way == .comesBack { try await open(a) }

                let png = try #require(ModelManager.testImage.pngData())
                photo.arrive(png)
                try? await ConvTest.waitUntil(timeout: .seconds(5)) { editor.attachmentsBar.attachments.count + draft(a) + draft(b) > 0 }
                await editor.importQueue.waitUntilIdle()
                await AppDataArea.mainTurns()
                let shown = editor.attachmentsBar.attachments.count
                let drafts = (a: draft(a), b: draft(b))
                FDConv.report("late photo, \(way.rawValue): photos in the open composer \(shown), in the draft of A \(drafts.a), of B \(drafts.b)")
                if way == .leaves {
                    #expect(shown == 0 && drafts.b == 0, "the photo dropped in A is in B: \(shown) in its composer, \(drafts.b) in its draft")
                    try await open(a)
                }
                let inA = editor.attachmentsBar.attachments.count
                FDConv.report("late photo, \(way.rawValue): photos in the composer of A, open again: \(inA)")
                #expect(inA == 1, "photos in the composer of A: \(inA)")
            }
        }
    }

    // Today: the photo is in B's composer and draft (1 each), and A has none.
    @Test @MainActor
    func `a photo dropped in one conversation that arrives after another was opened stays with the first`() async throws {
        try await Self.dropLatePhoto(.leaves)
    }

    @Test @MainActor
    func `control: a photo that arrives late in the conversation it was dropped in is in its composer`() async throws {
        try await Self.dropLatePhoto(.stays)
    }

    /// Guards the fix: the composer's storage is a new object after coming back.
    @Test @MainActor
    func `control: a photo that arrives after leaving a conversation and coming back is in its composer`() async throws {
        try await Self.dropLatePhoto(.comesBack)
    }

    // MARK: Done in the Template Editor, and Redo (Edit)

    /// A template open in the editor, changed elsewhere meanwhile (or not), then edited (or not) and Done.
    @MainActor
    static func finishEditingTemplate(_ name: String, changedElsewhere: Bool, renames: Bool) async throws -> ChatTemplate {
        let manager = ChatTemplateManager.shared
        let template = ChatTemplate(name: "Audit", avatar: ConversationIcon.data(emoji: "🧪"), prompt: "Old prompt.", inheritApplicationPrompt: true)
        manager.addTemplate(template)
        defer { manager.remove(for: template.id) }
        let editor = ChatTemplateEditorController(templateIdentifier: template.id)
        editor.loadViewIfNeeded()
        // As when the file of the same template arrives from another device.
        if changedElsewhere { manager.update(template.with { $0.prompt = "New prompt." }) }
        await AppDataArea.mainTurns()
        #expect(manager.template(for: template.id)?.prompt == (changedElsewhere ? "New prompt." : "Old prompt."))
        if renames { editor.template.name = "Renamed" }
        editor.checkTapped()
        await AppDataArea.mainTurns()
        await DataAreaQueue.drainAllQueues()
        await AppDataArea.mainTurns()
        let saved = try #require(manager.template(for: template.id))
        FDConv.report("\(name): after Done the name is \"\(saved.name)\", the prompt \"\(saved.prompt)\"")
        return saved
    }

    // Today: "Old prompt.", though nothing was edited here.
    @Test @MainActor
    func `Done in the template editor without an edit keeps the prompt changed on another device`() async throws {
        let saved = try await Self.finishEditingTemplate("template, nothing edited", changedElsewhere: true, renames: false)
        #expect(saved.prompt == "New prompt.", "the prompt is \"\(saved.prompt)\"")
    }

    // Today: the name is "Renamed", the prompt "Old prompt.".
    @Test @MainActor
    func `Done in the template editor after a new name keeps the prompt changed on another device`() async throws {
        let saved = try await Self.finishEditingTemplate("template, renamed", changedElsewhere: true, renames: true)
        #expect(saved.name == "Renamed")
        #expect(saved.prompt == "New prompt.", "the prompt is \"\(saved.prompt)\"")
    }

    @Test @MainActor
    func `control: Done in the template editor saves a new name`() async throws {
        let saved = try await Self.finishEditingTemplate("control, template", changedElsewhere: false, renames: true)
        #expect(saved.name == "Renamed" && saved.prompt == "Old prompt.")
    }

    /// Redo (Edit) chosen from a message's menu while the composer holds `text` and `photos` images; a question it asks is
    /// not answered.
    @MainActor
    static func redoOverDraft(_ name: String, text: String, photos: Int, _ check: @MainActor (_ text: String, _ photos: Int, _ asked: Int) -> Void) async throws {
        try await S.run(script: Script([.stream(Script.text("Old answer."))])) { h in
            try await h.sendAndWait("Old question.")
            try await withAsyncWindow { _, controller in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.use(conversation: h.conversation.id)
                defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
                let list = try #require(chatView.currentMessageListView)
                @MainActor func question() -> MessageListView.Entry? { list.entries.first { if case .userContent = $0 { true } else { false } } }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { question() != nil }

                let input = chatView.editor.inputEditor
                input.textView.text = text
                input.textViewDidChange(input.textView)
                for _ in 0 ..< photos { chatView.editor.attachmentsBar.insert(item: ConvTest.imageAttachment()) }
                chatView.editor.publishNewEditorStatus()
                #expect(chatView.editor.attachmentsBar.attachments.count == photos)

                let entry = try #require(question())
                let resolved = try #require(MessageMenuExecutor.subjectAndFacts(for: entry, in: list))
                let plan = MenuPlanner.plan(subject: resolved.subject, place: resolved.place, surface: .contextMenu, facts: resolved.facts)
                let items = plan.sections.flatMap { $0 }.compactMap { node -> MenuPlanItem? in
                    guard case let .item(item) = node, item.action == .redoEditMessage else { return nil }
                    return item
                }
                let redo = try #require(items.first, "the menu offers Redo (Edit)")
                var asked = 0
                list.messageMenuHost.confirmationPresenter = { _, _ in
                    asked += 1
                    return true
                }
                list.messageMenuHost.execute(redo, subject: resolved.subject)
                await AppDataArea.mainTurns()
                let left = (text: input.textView.text ?? "", photos: chatView.editor.attachmentsBar.attachments.count)
                let draft = ConversationManager.shared.getRichEditorObject(identifier: h.conversation.id)
                FDConv.report("\(name): questions asked \(asked); the composer holds \"\(left.text)\" and \(left.photos) photos, the stored draft \"\(draft?.text ?? "nil")\" and \(draft?.attachments.count ?? 0)")
                check(left.text, left.photos, asked)
            }
        }
    }

    // Today: nothing is asked, and the composer holds "Old question.".
    @Test @MainActor
    func `Redo (Edit) does not replace a half-written message without asking`() async throws {
        try await Self.redoOverDraft("redo over a text", text: "Half-written", photos: 0) { text, _, asked in
            #expect(text == "Half-written", "the composer holds \"\(text)\"; questions asked: \(asked)")
        }
    }

    // Today: nothing is asked, the photo is gone and the composer holds "Old question.".
    @Test @MainActor
    func `Redo (Edit) does not remove an unsent photo without asking`() async throws {
        try await Self.redoOverDraft("redo over a photo", text: "", photos: 1) { text, photos, asked in
            #expect(text.isEmpty && photos == 1, "the composer holds \"\(text)\" and \(photos) photos; questions asked: \(asked)")
        }
    }

    @Test @MainActor
    func `control: Redo (Edit) puts the message in an empty composer without a question`() async throws {
        try await Self.redoOverDraft("control, redo", text: "", photos: 0) { text, _, asked in
            #expect(text == "Old question." && asked == 0, "\"\(text)\", \(asked)")
        }
    }
}
