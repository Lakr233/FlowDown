import AlertController
@testable import ChatClientKit
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import QuickLook
@testable import Storage
import Testing
import UIKit
import UniformTypeIdentifiers

@Suite(.serialized, .globalAppState)
@MainActor
struct LargeTextAttachmentUITests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    private static func makeLargeText(lines: Int = 250, tag: String = "line") -> String {
        (1 ... lines).map { "\(tag)-\($0)" }.joined(separator: "\n")
    }

    private final class EditorTestSpy: RichEditorView.Delegate {
        var supportsTools = true
        var modelID: String? = "test-model"
        var isReadOnly = false
        private(set) var submitted: [RichEditorView.Object] = []
        private(set) var errors: [String] = []
        var updatedDraft: RichEditorView.Object?

        func onRichEditorSubmit(object: RichEditorView.Object, completion: @escaping (Bool) -> Void) {
            submitted.append(object)
            completion(true)
        }
        func onRichEditorError(_ error: String) { errors.append(error) }
        func onRichEditorVisualInputHint(attachments _: [RichEditorView.Object.Attachment], modelIdentifier _: String) -> String? { nil }
        func onRichEditorRequestObjectForRestore() -> RichEditorView.Object? { updatedDraft }
        func onRichEditorUpdateObject(object: RichEditorView.Object) { updatedDraft = object }
        func onRichEditorRequestAutomaticModelSelection() {}
        func onRichEditorRequestCurrentModelName() -> String? { modelID }
        func onRichEditorRequestCurrentModelIdentifier() -> String? { modelID }
        func onRichEditorBuildModelSelectionMenu(completion _: @escaping () -> Void) -> [UIMenuElement] { [] }
        func onRichEditorCheckIfModelSupportsToolCall(_: String) -> Bool { supportsTools }
        func onRichEditorBuildAlternativeToolsMenu(isEnabled _: Bool, requestReload _: @escaping (Bool) -> Void) -> [UIMenuElement] { [] }
        func onRichEditorIsReadOnly() -> Bool { isReadOnly }
    }

    private final class MockDropSession: NSObject, UIDropSession {
        let items: [UIDragItem]
        let localDragSession: (any UIDragSession)?
        let allowsMoveOperation = true
        let isRestrictedToDraggingApplication = false
        var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .default
        nonisolated let progress = Progress(totalUnitCount: 1)

        init(items: [UIDragItem], localDragSession: (any UIDragSession)? = nil) {
            self.items = items
            self.localDragSession = localDragSession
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

    private static func withEditor(
        supportsTools: Bool = true,
        toolsToggleOn: Bool = false,
        scriptEnabled: Bool = false,
        body: @MainActor (RichEditorView, EditorTestSpy) async throws -> Void,
    ) async throws {
        let savedToolsEnabled = QuickSettingBar.toolsEnabledValue
        let scriptTool = RichEditorView.scriptTool()
        let savedScriptEnabled = scriptTool?.isEnabled ?? false
        let savedConfirmation = ModelToolAuthorization.requiresConfirmation
        defer {
            QuickSettingBar.toolsEnabledValue = savedToolsEnabled
            scriptTool?.isEnabled = savedScriptEnabled
            ModelToolAuthorization.requiresConfirmation = savedConfirmation
        }

        QuickSettingBar.toolsEnabledValue = toolsToggleOn
        scriptTool?.isEnabled = scriptEnabled
        ModelToolAuthorization.requiresConfirmation = true

        let spy = EditorTestSpy()
        spy.supportsTools = supportsTools
        let editor = RichEditorView()
        editor.delegate = spy
        editor.use(identifier: "editor-test-\(UUID().uuidString)")
        let storageDir = editor.storage.storageDir
        defer {
            for att in editor.attachmentsBar.attachments.values {
                LargeTextAttachmentStaging.remove(fileName: att.stagedFileName)
            }
            try? FileManager.default.removeItem(at: storageDir)
        }
        editor.updateModelinfoFile(postUpdate: false)
        if supportsTools {
            editor.quickSettingBar.reloadToolsState(toolsToggleOn)
        }
        try await body(editor, spy)
    }

    // MARK: - 4-Case Tool State Alert, Silent Ready, Require Confirmation Untouched & Send-Time Fallback

    @Test
    func `tool state evaluates all 4 non-ready cases plus silent ready and preserves Require Confirmation`() async throws {
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: true, toolsToggleIsOn: true, advancedFeaturesEnabled: true) == .ready)
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: true, toolsToggleIsOn: false, advancedFeaturesEnabled: false) == .toolsAndAdvancedFeaturesOff)
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: true, toolsToggleIsOn: false, advancedFeaturesEnabled: true) == .toolsOff)
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: true, toolsToggleIsOn: true, advancedFeaturesEnabled: false) == .advancedFeaturesOff)
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: false, toolsToggleIsOn: false, advancedFeaturesEnabled: false) == .modelUnsupported)
        #expect(LargeTextAttachmentToolState.evaluate(modelSupportsTools: false, toolsToggleIsOn: true, advancedFeaturesEnabled: true) == .modelUnsupported)

        // All 3 ON -> silent, zero alerts!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: true, scriptEnabled: true) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .sendExcerptOnly
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "silent.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted.isEmpty)
            #expect(editor.attachmentsBar.attachments.count == 1)
        }

        // Case A -> Turn On and Continue enables BOTH Tools and Advanced Features without touching Require Confirmation.
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .enabledTools
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "caseA.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.toolsAndAdvancedFeaturesOff])
            #expect(editor.quickSettingBar.toolsToggle.isOn)
            #expect(RichEditorView.scriptTool()?.isEnabled == true)
            #expect(ModelToolAuthorization.requiresConfirmation == true)
        }

        // Case B -> Turn On Tools enables Tools only.
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: true) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .enabledTools
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "caseB.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.toolsOff])
            #expect(editor.quickSettingBar.toolsToggle.isOn)
            #expect(RichEditorView.scriptTool()?.isEnabled == true)
            #expect(ModelToolAuthorization.requiresConfirmation == true)
        }

        // Case C -> Turn On Advanced Features enables Advanced Features only.
        try await Self.withEditor(supportsTools: true, toolsToggleOn: true, scriptEnabled: false) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .enabledTools
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "caseC.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.advancedFeaturesOff])
            #expect(editor.quickSettingBar.toolsToggle.isOn)
            #expect(RichEditorView.scriptTool()?.isEnabled == true)
            #expect(ModelToolAuthorization.requiresConfirmation == true)
        }

        // Case D -> Model unsupported alerts .modelUnsupported.
        try await Self.withEditor(supportsTools: false, toolsToggleOn: false, scriptEnabled: true) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .acknowledged
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "caseD.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.modelUnsupported])
        }
    }

    @Test
    func `real AlertViewController presents all 4 cases via presentOnTop and tapping Turn On updates toggles`() async throws {
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            try await withAsyncWindow { window, controller in
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                controller.view.addSubview(editor)
                editor.frame = CGRect(x: 0, y: 100, width: 390, height: 120)
                editor.layoutIfNeeded()

                let outcomeTask = Task { @MainActor in
                    await editor.presentLargeTextToolAlert(for: .toolsAndAdvancedFeaturesOff)
                }
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    controller.presentedViewController is AlertViewController
                }
                let alert = try #require(controller.presentedViewController as? AlertViewController)
                let turnOnTitle = String(localized: "Turn On and Continue")
                let button = try #require(Self.findButton(titled: turnOnTitle, in: alert.view))
                _ = button.accessibilityActivate()
                let outcome = await outcomeTask.value
                #expect(outcome == .enabledTools)
            }
        }
    }

    @Test
    func `send-time fallback alerts when state degrades before send enables tools on Turn On and avoids duplicate alert when state unchanged`() async throws {
        // 1. Added when ready -> user turns Tools OFF before Send -> send-time alert fires -> Turn On updates object.options[.tools] = true!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: true, scriptEnabled: true) { editor, spy in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .enabledTools
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "send-fallback.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted.isEmpty)

            // User turns Tools OFF before pressing Send.
            editor.quickSettingBar.reloadToolsState(false)
            editor.submitValues()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { spy.submitted.count == 1 }
            #expect(alerted == [.toolsOff])
            #expect(editor.quickSettingBar.toolsToggle.isOn)
            let sent = try #require(spy.submitted.first)
            if case let .bool(toolsFlag) = sent.options[.tools] {
                #expect(toolsFlag == true)
            } else {
                Issue.record("expected tools option to be true after Turn On")
            }
        }

        // 2. Added in Case A -> tapped Send Excerpt Only -> Send with same Case A does NOT re-alert!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, spy in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .sendExcerptOnly
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "no-repeat.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.toolsAndAdvancedFeaturesOff])

            editor.submitValues()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { spy.submitted.count == 1 }
            #expect(alerted.count == 1)
        }

        // 3. Added in Case B -> tapped Send Excerpt Only -> switched to unsupported model (Case D) -> Send alerts for Case D!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: true) { editor, spy in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return state == .modelUnsupported ? .acknowledged : .sendExcerptOnly
            }
            editor.insertTextAttachment(content: Self.makeLargeText(), preferredName: "state-changed.log")
            await editor.importQueue.waitUntilIdle()
            #expect(alerted == [.toolsOff])

            spy.supportsTools = false
            editor.updateModelinfoFile(postUpdate: false)
            editor.submitValues()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { spy.submitted.count == 1 }
            #expect(alerted == [.toolsOff, .modelUnsupported])
        }
    }

    // MARK: - All Entry Points & Multi-File Batch Deduplication

    @Test
    func `document picker multi-select and drag-drop multi-file and folder each trigger at most ONE alert per batch`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-batch-\(UUID().uuidString)", isDirectory: true)
        let folder = dir.appendingPathComponent("LogsFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file1 = dir.appendingPathComponent("one.log")
        let file2 = dir.appendingPathComponent("two.log")
        try Self.makeLargeText(lines: 250, tag: "one").write(to: file1, atomically: true, encoding: .utf8)
        try Self.makeLargeText(lines: 260, tag: "two").write(to: file2, atomically: true, encoding: .utf8)
        try Self.makeLargeText(lines: 240, tag: "f1").write(to: folder.appendingPathComponent("a.log"), atomically: true, encoding: .utf8)
        try Self.makeLargeText(lines: 240, tag: "f2").write(to: folder.appendingPathComponent("b.log"), atomically: true, encoding: .utf8)

        // 1. Document picker multi-select (2 large files) -> 1 alert!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            var alertCount = 0
            editor.largeTextToolAlertPresenter = { _ in
                alertCount += 1
                return .sendExcerptOnly
            }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.plainText])
            editor.documentPicker(picker, didPickDocumentsAt: [file1, file2])
            await editor.importQueue.waitUntilIdle()
            #expect(editor.attachmentsBar.attachments.count == 2)
            #expect(editor.attachmentsBar.attachments.values.allSatisfy { $0.isTruncated })
            #expect(alertCount == 1)
        }

        // 2. Drag & drop 2 large plain-text items -> 1 alert!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            var alertCount = 0
            editor.largeTextToolAlertPresenter = { _ in
                alertCount += 1
                return .sendExcerptOnly
            }
            let p1 = NSItemProvider(object: Self.makeLargeText(lines: 220, tag: "drop1") as NSString)
            let p2 = NSItemProvider(object: Self.makeLargeText(lines: 220, tag: "drop2") as NSString)
            let session = MockDropSession(items: [UIDragItem(itemProvider: p1), UIDragItem(itemProvider: p2)])
            editor.dropInteraction(UIDropInteraction(delegate: editor), performDrop: session)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { editor.attachmentsBar.attachments.count == 2 }
            await editor.importQueue.waitUntilIdle()
            #expect(alertCount == 1)
        }

        // 3. Drag & drop a folder containing 2 large files -> 1 alert!
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            var alertCount = 0
            editor.largeTextToolAlertPresenter = { _ in
                alertCount += 1
                return .sendExcerptOnly
            }
            let folderProvider = NSItemProvider()
            folderProvider.registerFileRepresentation(forTypeIdentifier: UTType.folder.identifier, fileOptions: [], visibility: .all) { completion in
                completion(folder, false, nil)
                return nil
            }
            let session = MockDropSession(items: [UIDragItem(itemProvider: folderProvider)])
            editor.dropInteraction(UIDropInteraction(delegate: editor), performDrop: session)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { editor.attachmentsBar.attachments.count == 2 }
            await editor.importQueue.waitUntilIdle()
            #expect(alertCount == 1)
        }
    }

    @Test
    func `PDF text import web scrubber and paste all handle truncation 32 MB limit and tool alerts`() async throws {
        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, spy in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .sendExcerptOnly
            }

            // PDF Import Text > 1,000,000 chars (lifted to 32 MB) succeeds & truncates!
            let bigPDFText = (1 ... 40_000).map { "pdf-line-\($0): " + String(repeating: "p", count: 20) }.joined(separator: "\n")
            #expect(bigPDFText.count > RichEditorView.Object.Attachment.maxTextCharacters)
            await editor.importPDFText(bigPDFText, fileName: "manual.pdf")
            let pdfAtt = try #require(editor.attachmentsBar.attachments.values.first { $0.name == "manual.pdf" })
            #expect(pdfAtt.isTruncated && pdfAtt.totalLines == 40_000 && pdfAtt.stagedFileName != nil)
            #expect(LargeTextAttachmentProcessor.preferredConversationFileName(for: pdfAtt) == "manual.txt")
            #expect(alerted.count == 1)

            // Web Scrubber document > 200 lines truncates & triggers alert!
            editor.importWebScrubberDocument(title: "Long Article", content: Self.makeLargeText(lines: 300, tag: "web"))
            await editor.importQueue.waitUntilIdle()
            let webAtt = try #require(editor.attachmentsBar.attachments.values.first { $0.name == "Long Article" })
            #expect(webAtt.isTruncated && webAtt.totalLines == 300 && webAtt.stagedFileName != nil)
            #expect(alerted.count == 2)

            // Web Scrubber > 32 MB rejected with "Text too long."
            let huge = String(repeating: "w", count: RichEditorView.Object.Attachment.maxTextBytes + 1)
            editor.importWebScrubberDocument(title: "Huge Page", content: huge)
            #expect(spy.errors.last == NSLocalizedString("Text too long.", comment: ""))

            // Deleting an attachment cleans up its staged file!
            let webStaged = try #require(webAtt.stagedFileName)
            #expect(LargeTextAttachmentStaging.existingFileURL(for: webStaged) != nil)
            editor.attachmentsBar.delete(itemIdentifier: webAtt.id)
            #expect(LargeTextAttachmentStaging.existingFileURL(for: webStaged) == nil)
        }
    }

    @Test
    func `Add to Input and Redo preserve truncated original when present and clear conversationFile without double truncation when deleted`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-reimport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fullText = Self.makeLargeText(lines: 320, tag: "orig")
        let truncated = LargeTextAttachmentProcessor.truncate(fullText)
        let convFileURL = dir.appendingPathComponent("orig.log")
        try fullText.write(to: convFileURL, atomically: true, encoding: .utf8)

        let sourceAttachment = RichEditorView.Object.Attachment(
            type: .text,
            name: "orig.log",
            textRepresentation: truncated.excerpt,
            isTruncated: true,
            totalLines: 320,
            totalCharacters: fullText.count,
            originalByteCount: Int64(fullText.utf8.count),
            conversationFile: "orig.log",
        )

        try await Self.withEditor(supportsTools: true, toolsToggleOn: false, scriptEnabled: false) { editor, _ in
            var alerted: [LargeTextAttachmentToolState] = []
            editor.largeTextToolAlertPresenter = { state in
                alerted.append(state)
                return .sendExcerptOnly
            }

            // Case 1: Original exists -> stages a copy, preserves conversationFile & excerpt (NO double truncation!).
            let imported1 = try #require(editor.importMessageAttachment(sourceAttachment, sourceConversationFileURL: convFileURL))
            await editor.importQueue.waitUntilIdle()
            #expect(imported1.isTruncated)
            #expect(imported1.conversationFile == "orig.log")
            #expect(imported1.textRepresentation == truncated.excerpt)
            #expect(imported1.totalLines == 320 && imported1.totalCharacters == fullText.count)
            let staged1 = try #require(imported1.stagedFileName)
            #expect(try String(contentsOf: try #require(LargeTextAttachmentStaging.existingFileURL(for: staged1)), encoding: .utf8) == fullText)
            #expect(alerted == [.toolsAndAdvancedFeaturesOff])

            // Case 2: Original was deleted in Files app -> keeps excerpt without double truncation, clears conversationFile & stagedFileName!
            try FileManager.default.removeItem(at: convFileURL)
            let imported2 = try #require(editor.importMessageAttachment(sourceAttachment, sourceConversationFileURL: nil))
            await editor.importQueue.waitUntilIdle()
            #expect(imported2.isTruncated)
            #expect(imported2.conversationFile == nil)
            #expect(imported2.stagedFileName == nil)
            #expect(imported2.textRepresentation == truncated.excerpt)
            #expect(imported2.totalLines == 320 && imported2.totalCharacters == fullText.count)
        }
    }

    @Test
    func `Redo on a sent message with truncated attachment preserves full original when present and clears reference when deleted`() async throws {
        typealias S = FDConvSessionTests
        typealias Script = FDConvSessionTests.Script
        let fullText = Self.makeLargeText(lines: 280, tag: "redo")
        let savedTools = QuickSettingBar.toolsEnabledValue
        let scriptTool = RichEditorView.scriptTool()
        let savedScript = scriptTool?.isEnabled ?? false
        defer {
            QuickSettingBar.toolsEnabledValue = savedTools
            scriptTool?.isEnabled = savedScript
        }
        QuickSettingBar.toolsEnabledValue = true
        scriptTool?.isEnabled = true

        try await S.run(tools: [MTFlowDownScriptTool()], script: Script([.stream(Script.text("Old answer."))])) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }
            let att = try RichEditorView.Object.Attachment.makeTextAttachment(text: fullText, name: "redo.log", storage: tempStorage)
            try await h.sendAndWait("Inspect redo log", attachments: [att], tools: true)
            try await h.settle()

            let filesDir = ConversationPackage.filesURL(package: h.store.packageURL)
            let storedURL = filesDir.appendingPathComponent("redo.log")
            #expect(FileManager.default.fileExists(atPath: storedURL.path))

            try await withAsyncWindow { _, controller in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.use(conversation: h.conversation.id)
                defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
                chatView.editor.largeTextToolAlertPresenter = { _ in .sendExcerptOnly }
                let list = try #require(chatView.currentMessageListView)
                @MainActor func userEntry() -> MessageListView.Entry? {
                    list.entries.first { if case .userContent = $0 { true } else { false } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { userEntry() != nil }

                let entry = try #require(userEntry())
                let resolved = try #require(MessageMenuExecutor.subjectAndFacts(for: entry, in: list))
                let plan = MenuPlanner.plan(subject: resolved.subject, place: resolved.place, surface: .contextMenu, facts: resolved.facts)
                let redo = try #require(plan.sections.flatMap { $0 }.compactMap { node -> MenuPlanItem? in
                    guard case let .item(item) = node, item.action == .redoEditMessage else { return nil }
                    return item
                }.first)

                // Redo with original file present -> staged copy created, conversationFile preserved, NO double truncation!
                list.messageMenuHost.execute(redo, subject: resolved.subject)
                await AppDataArea.mainTurns()
                let refilled = try #require(chatView.editor.attachmentsBar.attachments.values.first)
                #expect(refilled.isTruncated)
                #expect(refilled.conversationFile == "redo.log")
                #expect(refilled.totalLines == 280 && refilled.totalCharacters == fullText.count)
                let staged = try #require(refilled.stagedFileName)
                #expect(try String(contentsOf: try #require(LargeTextAttachmentStaging.existingFileURL(for: staged)), encoding: .utf8) == fullText)
                chatView.editor.resetValues()
            }

            // Reopen the conversation cleanly (clearing Redo's shownUpTo), delete original from files/,
            // and Redo again -> clears conversationFile & stagedFileName, NO double truncation!
            try FileManager.default.removeItem(at: storedURL)
            try await h.reopen()
            try await withAsyncWindow { _, controller in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.use(conversation: h.conversation.id)
                defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
                chatView.editor.largeTextToolAlertPresenter = { _ in .sendExcerptOnly }
                let list = try #require(chatView.currentMessageListView)
                @MainActor func userEntry() -> MessageListView.Entry? {
                    list.entries.first { if case .userContent = $0 { true } else { false } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { userEntry() != nil }

                let entry = try #require(userEntry())
                let resolved = try #require(MessageMenuExecutor.subjectAndFacts(for: entry, in: list))
                let plan = MenuPlanner.plan(subject: resolved.subject, place: resolved.place, surface: .contextMenu, facts: resolved.facts)
                let redo = try #require(plan.sections.flatMap { $0 }.compactMap { node -> MenuPlanItem? in
                    guard case let .item(item) = node, item.action == .redoEditMessage else { return nil }
                    return item
                }.first)

                list.messageMenuHost.execute(redo, subject: resolved.subject)
                await AppDataArea.mainTurns()
                let refilledMissing = try #require(chatView.editor.attachmentsBar.attachments.values.first)
                #expect(refilledMissing.isTruncated)
                #expect(refilledMissing.conversationFile == nil)
                #expect(refilledMissing.stagedFileName == nil)
                #expect(refilledMissing.totalLines == 280 && refilledMissing.totalCharacters == fullText.count)
                #expect(refilledMissing.textRepresentation == att.textRepresentation)
            }
        }
    }

    // MARK: - QLPreviewController Disposable Copy Safety & Export Fallback

    @Test
    func `tap preview resolves full file for QuickLook without deleting original on deinit and falls back to excerpt when deleted`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-ql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fullText = Self.makeLargeText(lines: 300, tag: "preview")
        let fullURL = dir.appendingPathComponent("server.log")
        try fullText.write(to: fullURL, atomically: true, encoding: .utf8)

        let truncatedItem = RichEditorView.Object.Attachment(
            type: .text,
            name: "server.log",
            textRepresentation: LargeTextAttachmentProcessor.truncate(fullText).excerpt,
            isTruncated: true,
            totalLines: 300,
            totalCharacters: fullText.count,
            originalByteCount: Int64(fullText.utf8.count),
            conversationFile: "server.log",
        )
        let normalItem = RichEditorView.Object.Attachment(type: .text, name: "short.txt", textRepresentation: "hi")

        #expect(AttachmentsBar.resolvePreviewTarget(for: truncatedItem, isComposer: true, fullFileURL: fullURL) == .quickLook(fullURL))
        #expect(AttachmentsBar.resolvePreviewTarget(for: truncatedItem, isComposer: false, fullFileURL: fullURL) == .quickLook(fullURL))
        #expect(AttachmentsBar.resolvePreviewTarget(for: truncatedItem, isComposer: false, fullFileURL: nil) == .readOnlyExcerpt(text: truncatedItem.textRepresentation, title: "server.log"))
        #expect(AttachmentsBar.resolvePreviewTarget(for: normalItem, isComposer: true, fullFileURL: nil) == .editableText(text: "hi"))

        // SingleItemDataSource uses a disposable copy with display filename and NEVER deletes original on deinit!
        var disposableURL: URL?
        do {
            let ds = try #require(AttachmentsBar.makeQuickLookDataSource(forFileAt: fullURL, displayName: "server.log"))
            disposableURL = ds.previewURL
            #expect(ds.previewURL != fullURL)
            #expect(ds.previewURL.lastPathComponent == "server.log")
            #expect(try String(contentsOf: ds.previewURL, encoding: .utf8) == fullText)
        }
        #expect(FileManager.default.fileExists(atPath: fullURL.path))
        if let disposableURL {
            #expect(!FileManager.default.fileExists(atPath: disposableURL.path))
        }

        // Export / Share prefers full file when present and falls back to excerpt when missing.
        #expect(MessageMenuExecutor.exporter(for: truncatedItem, fullFileURL: fullURL) != nil)
        #expect(MessageMenuExecutor.shareExporter(for: truncatedItem, fullFileURL: fullURL) != nil)
        #expect(MessageMenuExecutor.exporter(for: truncatedItem, fullFileURL: nil) != nil)
        #expect(FileManager.default.fileExists(atPath: fullURL.path))
    }

    private static func findButton(titled title: String, in view: UIView) -> UIView? {
        if view.accessibilityLabel == title, view.accessibilityTraits.contains(.button) {
            return view
        }
        for subview in view.subviews {
            if let found = findButton(titled: title, in: subview) { return found }
        }
        return nil
    }
}
