import AppIntents
@testable import ChatClientKit
import Combine
import ConfigurableKit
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

/// What was not sent or saved yet: a photo that arrives late, a draft at quit, the template editor, Redo (Edit).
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
        func fail() { lock.withLock { deliver }?(nil, CocoaError(.fileReadUnknown)) }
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

    @MainActor
    private final class ComposerSpy: RichEditorView.Delegate {
        private(set) var sent: [RichEditorView.Object] = []
        private(set) var errors: [String] = []

        func onRichEditorSubmit(object: RichEditorView.Object, completion: @escaping (Bool) -> Void) {
            sent.append(object)
            completion(true)
        }

        func onRichEditorError(_ error: String) { errors.append(error) }
        func onRichEditorVisualInputHint(attachments _: [RichEditorView.Object.Attachment], modelIdentifier _: String) -> String? { nil }
        func onRichEditorRequestObjectForRestore() -> RichEditorView.Object? { nil }
        func onRichEditorUpdateObject(object _: RichEditorView.Object) {}
        func onRichEditorRequestAutomaticModelSelection() {}
        func onRichEditorRequestCurrentModelName() -> String? { nil }
        func onRichEditorRequestCurrentModelIdentifier() -> String? { nil }
        func onRichEditorBuildModelSelectionMenu(completion _: @escaping () -> Void) -> [UIMenuElement] { [] }
        func onRichEditorCheckIfModelSupportsToolCall(_: String) -> Bool { false }
        func onRichEditorBuildAlternativeToolsMenu(isEnabled _: Bool, requestReload _: @escaping (Bool) -> Void) -> [UIMenuElement] { [] }
    }

    /// A composer on screen with a text in it and a dropped photo that is still loading.
    @MainActor
    private static func withLoadingPhoto(_ body: @MainActor (RichEditorView, ComposerSpy, LatePhoto) async throws -> Void) async throws {
        let spy = ComposerSpy()
        let editor = RichEditorView()
        editor.delegate = spy
        let photo = LatePhoto()
        try await withAsyncWindow { _, controller in
            controller.view.addSubview(editor)
            NSLayoutConstraint.activate([
                editor.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
                editor.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
                editor.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
            ])
            editor.use(identifier: UUID().uuidString)
            let folder = editor.storage.storageDir
            defer { try? FileManager.default.removeItem(at: folder) }
            editor.inputEditor.set(text: "Look at this")
            editor.dropInteraction(UIDropInteraction(delegate: editor), performDrop: DropSession(items: [UIDragItem(itemProvider: photo.provider)]))
            try await ConvTest.waitUntil(timeout: .seconds(10)) { photo.isAskedFor }
            await AppDataArea.mainTurns()
            try await body(editor, spy, photo)
        }
    }

    @MainActor
    private static func cells(_ editor: RichEditorView) -> [UICollectionViewCell] {
        editor.layoutIfNeeded()
        editor.attachmentsBar.layoutIfNeeded()
        editor.attachmentsBar.collectionView.layoutIfNeeded()
        return editor.attachmentsBar.collectionView.visibleCells
    }

    @MainActor
    private static func descendant<T: UIView>(_: T.Type, of view: UIView) -> T? {
        for subview in view.subviews {
            if let match = subview as? T ?? descendant(T.self, of: subview) { return match }
        }
        return nil
    }

    @Test @MainActor
    func `a message waits for its photo that is still loading`() async throws {
        try await Self.withLoadingPhoto { editor, spy, photo in
            #expect(!editor.inputEditor.sendButton.isEnabled, "Send is offered while the photo loads")
            editor.submitValues()
            #expect(spy.sent.isEmpty, "sent with \(spy.sent.first?.attachments.count ?? 0) photos")

            try? await ConvTest.waitUntil { Self.cells(editor).count == 1 }
            let cell = Self.cells(editor).first
            #expect(cell?.bounds.size == editor.attachmentsBar.itemSize)
            #expect(cell.flatMap { Self.descendant(UIActivityIndicatorView.self, of: $0) }?.isAnimating == true, "the cell shows that the photo loads")

            photo.arrive(try #require(ModelManager.testImage.pngData()))
            try await ConvTest.waitUntil(timeout: .seconds(10)) { editor.attachmentsBar.attachments.count == 1 }
            #expect(editor.inputEditor.sendButton.isEnabled)
            editor.submitValues()
            #expect(spy.sent.count == 1 && spy.sent.first?.attachments.count == 1)
        }
    }

    @Test @MainActor
    func `a photo that fails to load leaves and says so`() async throws {
        try await Self.withLoadingPhoto { editor, spy, photo in
            photo.fail()
            try? await ConvTest.waitUntil(timeout: .seconds(5)) { !spy.errors.isEmpty }
            #expect(spy.errors == [String(localized: "Failed to process image.")])
            #expect(editor.attachmentsBar.heightPublisher.value == 0 && editor.inputEditor.sendButton.isEnabled)
        }
    }

    @Test @MainActor
    func `a photo removed while it loads does not come back`() async throws {
        try await Self.withLoadingPhoto { editor, spy, photo in
            try? await ConvTest.waitUntil { Self.cells(editor).count == 1 }
            let cell = try #require(Self.cells(editor).first)
            let remove = try #require(Self.descendant(UIButton.self, of: cell))
            #expect(!remove.isHidden && remove.accessibilityLabel != nil)
            remove.sendActions(for: .touchUpInside)
            #expect(editor.attachmentsBar.heightPublisher.value == 0 && editor.inputEditor.sendButton.isEnabled)

            photo.arrive(try #require(ModelManager.testImage.pngData()))
            // What arrives late gets its turn on the main queue, then in the import queue.
            await AppDataArea.mainTurns(10)
            await editor.importQueue.waitUntilIdle()
            #expect(editor.attachmentsBar.attachments.isEmpty && spy.errors.isEmpty)
        }
    }

    @Test @MainActor
    func `a loading photo is shown only in its own conversation`() async throws {
        try await Self.withLoadingPhoto { editor, _, _ in
            let own = editor.storage.storageDir.lastPathComponent
            let other = UUID().uuidString
            defer { try? FileManager.default.removeItem(at: RichEditorView.temporaryStorage.appendingPathComponent(other)) }
            editor.prepareForReuse()
            editor.use(identifier: other)
            #expect(editor.attachmentsBar.heightPublisher.value == 0 && editor.inputEditor.sendButton.isEnabled)
            editor.prepareForReuse()
            editor.use(identifier: own)
            #expect(editor.attachmentsBar.heightPublisher.value > 0 && !editor.inputEditor.sendButton.isEnabled)
        }
    }

    // MARK: A Message Put Back

    /// A send stopped before it started puts its message back in the composer, which holds `draft` by then.
    @MainActor
    private static func stopSend(of sent: RichEditorView.Object, over draft: RichEditorView.Object?) async throws -> RichEditorView.Object? {
        var left: RichEditorView.Object?
        try await S.run(script: Script([])) { h in
            let manager = ConversationManager.shared
            defer { manager.setRichEditorObject(identifier: h.conversation.id, nil) }
            manager.setRichEditorObject(identifier: h.conversation.id, draft)
            let ended = ConvTest.Flag()
            h.session.doInfere(modelID: h.modelID, inputObject: sent) { ended.value = true }
            h.session.currentTask?.cancel()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { ended.value }
            await AppDataArea.mainTurns()
            left = manager.getRichEditorObject(identifier: h.conversation.id)
        }
        return left
    }

    @Test @MainActor
    func `a message that was not sent does not replace photos chosen after it`() async throws {
        let photo = ConvTest.imageAttachment()
        let left = try await Self.stopSend(of: .init(text: "Hello."), over: .init(attachments: [photo]))
        #expect(left?.text.isEmpty == true && left?.attachments.map(\.id) == [photo.id], "the composer holds \"\(left?.text ?? "nil")\" and \(left?.attachments.count ?? 0) photos")
    }

    @Test @MainActor
    func `control: a message that was not sent is put back in an empty composer, or over itself`() async throws {
        let photo = ConvTest.imageAttachment()
        let sent = RichEditorView.Object(text: "Attached 1 Documents", attachments: [photo])
        for draft in [nil, RichEditorView.Object(), RichEditorView.Object(attachments: [photo])] as [RichEditorView.Object?] {
            let left = try await Self.stopSend(of: sent, over: draft)
            #expect(left?.text == sent.text && left?.attachments.map(\.id) == [photo.id])
        }
    }

    // MARK: Quitting

    private final class StoredDrafts {
        @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
        var objects: [Conversation.ID: RichEditorView.Object]
    }

    @Test @MainActor
    func `a draft typed just before quitting is saved`() {
        let id = UUID().uuidString
        ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "Last words"))
        defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
        var stored: String?
        saveDraftsThenExit { stored = StoredDrafts().objects[id]?.text }
        #expect(stored == "Last words")
    }

    @Test @MainActor
    func `quitting does not wait for a save that hangs`() {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var hasExited = false
        saveDraftsThenExit(timeout: .milliseconds(50), save: { release.wait() }) { hasExited = true }
        #expect(hasExited)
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

    @Test @MainActor
    func `Done in the template editor without an edit keeps the prompt changed on another device`() async throws {
        let saved = try await Self.finishEditingTemplate("template, nothing edited", changedElsewhere: true, renames: false)
        #expect(saved.prompt == "New prompt.", "the prompt is \"\(saved.prompt)\"")
    }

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

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func `settings with an edited template cannot be swiped away without a question`() async throws {
            let manager = ChatTemplateManager.shared
            let template = ChatTemplate(name: "Unsaved", avatar: ConversationIcon.data(emoji: "🧪"), prompt: "Old prompt.", inheritApplicationPrompt: true)
            manager.addTemplate(template)
            defer { manager.remove(for: template.id) }
            try await withAsyncWindow(makeKey: true) { _, controller in
                let settings = SettingController()
                controller.present(settings, animated: false)
                let editor = ChatTemplateEditorController(templateIdentifier: template.id)
                settings.pushViewController(editor, animated: false)
                try await ConvTest.waitUntil(timeout: .seconds(10)) { editor.viewIfLoaded?.window != nil }
                await AppDataArea.mainTurns()
                var asked: [MenuConfirmation] = []
                var confirm: (@MainActor () -> Void)?
                editor.menuHost.confirmationPresenter = { confirmation, onConfirm in
                    asked.append(confirmation)
                    confirm = onConfirm
                    return true
                }
                #expect(!settings.isModalInPresentation, "nothing is edited yet")

                editor.textEditor.text = "New prompt."
                editor.textViewDidChange(editor.textEditor)
                #expect(settings.isModalInPresentation, "swiping would lose the new prompt")
                editor.textEditor.text = "Old prompt."
                editor.textViewDidChange(editor.textEditor)
                #expect(!settings.isModalInPresentation, "the edit was taken back")

                editor.template.name = "Renamed"
                let sheet = try #require(settings.presentationController)
                sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
                #expect(asked.map(\.title) == [String(localized: "Discard Changes?")])
                #expect(asked.first?.confirmTitle == String(localized: "Discard Changes") && asked.first?.cancelTitle == String(localized: "Keep Editing"))
                #expect(controller.presentedViewController === settings && settings.topViewController === editor)

                // A copy opened on top hides the edits, and does not lose them.
                let copy = ChatTemplateEditorController(templateIdentifier: template.id)
                settings.pushViewController(copy, animated: false)
                await AppDataArea.mainTurns()
                #expect(settings.isModalInPresentation)
                settings.popViewController(animated: false)
                await AppDataArea.mainTurns()

                let discard = try #require(confirm)
                discard()
                try await ConvTest.waitUntil(timeout: .seconds(10)) { controller.presentedViewController == nil }
                #expect(manager.template(for: template.id)?.name == "Unsaved")
            }
        }
    #else
        @Test @MainActor
        func `Escape in an edited template asks first`() throws {
            let manager = ChatTemplateManager.shared
            let template = ChatTemplate(name: "Unsaved", avatar: ConversationIcon.data(emoji: "🧪"), prompt: "Old prompt.", inheritApplicationPrompt: true)
            manager.addTemplate(template)
            defer { manager.remove(for: template.id) }
            let settings = SettingController()
            let editor = ChatTemplateEditorController(templateIdentifier: template.id)
            settings.content.pushViewController(editor, animated: false)
            var asked = 0
            editor.menuHost.confirmationPresenter = { _, _ in
                asked += 1
                return true
            }
            editor.template.name = "Renamed"
            settings.escapePressed()
            #expect(asked == 1 && settings.content.topViewController === editor)
        }
    #endif

    /// Redo (Edit) chosen from a message's menu while the composer holds `text` and `photos` images; a question it asks is
    /// not answered.
    @MainActor
    static func redoOverDraft(_ name: String, text: String, photos: Int, confirms: Bool = false, _ check: @MainActor (_ text: String, _ photos: Int, _ asked: Int) -> Void) async throws {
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
                list.messageMenuHost.confirmationPresenter = { _, onConfirm in
                    asked += 1
                    if confirms { onConfirm() }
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

    @Test @MainActor
    func `Redo (Edit) does not replace a half-written message without asking`() async throws {
        try await Self.redoOverDraft("redo over a text", text: "Half-written", photos: 0) { text, _, asked in
            #expect(text == "Half-written", "the composer holds \"\(text)\"; questions asked: \(asked)")
        }
    }

    @Test @MainActor
    func `Redo (Edit) does not remove an unsent photo without asking`() async throws {
        try await Self.redoOverDraft("redo over a photo", text: "", photos: 1) { text, photos, asked in
            #expect(text.isEmpty && photos == 1, "the composer holds \"\(text)\" and \(photos) photos; questions asked: \(asked)")
        }
    }

    @Test @MainActor
    func `Redo (Edit) replaces the draft once that is confirmed`() async throws {
        try await Self.redoOverDraft("redo, confirmed", text: "Half-written", photos: 1, confirms: true) { text, photos, asked in
            #expect(text == "Old question." && photos == 0 && asked == 1, "\"\(text)\", \(photos), \(asked)")
        }
    }

    @Test @MainActor
    func `control: Redo (Edit) puts the message in an empty composer without a question`() async throws {
        try await Self.redoOverDraft("control, redo", text: "", photos: 0) { text, _, asked in
            #expect(text == "Old question." && asked == 0, "\"\(text)\", \(asked)")
        }
    }
}
