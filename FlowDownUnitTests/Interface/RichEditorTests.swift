import Combine
@testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@MainActor
private final class RichEditorDelegateSpy: RichEditorView.Delegate {
    var storedObject: RichEditorView.Object?
    var modelIdentifier: String?
    var supportsToolCall = false
    var modelIcon: UIImage?
    var visionModels: Set<String> = []
    private(set) var updatedObjects: [RichEditorView.Object] = []
    private(set) var submittedObjects: [RichEditorView.Object] = []
    private(set) var errors: [String] = []
    static let visualHint = "image cannot be read"

    func onRichEditorSubmit(object: RichEditorView.Object, completion _: @escaping (Bool) -> Void) { submittedObjects.append(object) }
    func onRichEditorError(_ error: String) { errors.append(error) }
    func onRichEditorTogglesUpdate(object _: RichEditorView.Object) {}
    func onRichEditorRequestObjectForRestore() -> RichEditorView.Object? { storedObject }
    func onRichEditorRequestAutomaticModelSelection() {}
    func onRichEditorRequestCurrentModelName() -> String? { modelIdentifier }
    func onRichEditorRequestCurrentModelIcon() -> UIImage? { modelIcon }
    func onRichEditorRequestCurrentModelIdentifier() -> String? { modelIdentifier }
    func onRichEditorBuildModelSelectionMenu(completion _: @escaping () -> Void) -> [UIMenuElement] { [] }
    func onRichEditorBuildAlternativeModelMenu() -> [UIMenuElement] { [] }
    func onRichEditorCheckIfModelSupportsToolCall(_: String) -> Bool { supportsToolCall }
    func onRichEditorBuildAlternativeToolsMenu(isEnabled _: Bool, requestReload _: @escaping (Bool) -> Void) -> [UIMenuElement] { [] }

    func onRichEditorUpdateObject(object: RichEditorView.Object) {
        updatedObjects.append(object)
        storedObject = object
    }

    func onRichEditorVisualInputHint(attachments: [RichEditorView.Object.Attachment], modelIdentifier: String) -> String? {
        guard !modelIdentifier.isEmpty else { return nil }
        return ConversationSession.hasImagesRequiringVisualInput(attachments, modelCapabilities: visionModels.contains(modelIdentifier) ? [.visual] : []) ? Self.visualHint : nil
    }
}

@Suite(.serialized)
@MainActor
struct RichEditorViewTests {
    private func makeAttachment(type: RichEditorView.Object.Attachment.AttachmentType, name: String = "square.png", text: String = "") -> RichEditorView.Object.Attachment {
        .init(type: type, name: name, previewImage: .init(), imageRepresentation: .init(), textRepresentation: text, storageSuffix: UUID().uuidString)
    }

    private func makeEditor(model: String? = nil, vision: Set<String> = [], supportsTools: Bool = false, stored: RichEditorView.Object? = nil) -> (RichEditorView, RichEditorDelegateSpy) {
        let spy = RichEditorDelegateSpy()
        (spy.modelIdentifier, spy.visionModels, spy.supportsToolCall, spy.storedObject) = (model, vision, supportsTools, stored)
        let editor = RichEditorView()
        editor.delegate = spy
        return (editor, spy)
    }

    private func withTempFile(ext: String, data: Data, _ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url)
    }

    @Test
    func richEditor_draftsRestoreModelChipAndRejectedFiles() async throws {
        withUserDefaultsKey(QuickSettingBar.toolsEnabledKey) { _ in
            QuickSettingBar.toolsEnabledValue = true
            let (editor, spy) = makeEditor(model: "tool-capable-model", supportsTools: true, stored: .init(text: "hello"))
            editor.quickSettingBar.updateToolCallAvailability(false)
            editor.use(identifier: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: editor.storage.storageDir) }
            #expect(editor.quickSettingBar.toolsToggle.isOn && editor.inputEditor.textView.text == "hello" && !spy.updatedObjects.contains(where: { $0.text.isEmpty }) && spy.storedObject?.text == "hello")
        }

        let (editor, spy) = makeEditor()
        editor.attachmentsBar.insert(item: makeAttachment(type: .text, name: "notes.txt", text: "notes"))
        #expect(spy.updatedObjects.last?.text == "" && spy.updatedObjects.last?.attachments.count == 1)
        editor.submitValues()
        #expect(spy.submittedObjects.count == 1 && spy.submittedObjects.first?.text == String(localized: "Attached \(1) Documents") && spy.submittedObjects.first?.attachments.count == 1)

        let (restored, restoredSpy) = makeEditor(model: "text-only", stored: .init(text: "look", attachments: [makeAttachment(type: .image)]))
        withExtendedLifetime(restoredSpy) {
            restored.use(identifier: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: restored.storage.storageDir) }
            #expect(restored.collectObject().attachments.count == 1 && restored.visualInputHint.isActive)
        }

        let (chipEditor, chipSpy) = makeEditor(model: "some-model")
        chipSpy.modelIcon = UIImage(systemName: "icloud")
        chipEditor.updateModelinfoFile(postUpdate: false)
        let chip = chipEditor.quickSettingBar.modelPicker
        #expect(chip.iconView.image?.isSymbolImage == true)
        chipSpy.modelIcon = nil
        chipEditor.updateModelinfoFile(postUpdate: false)
        #expect(chip.iconView.image != nil && chip.iconView.image?.isSymbolImage == false && chip.textLabel.text == "some-model")

        try withTemporaryStorage { storage in
            try withTempFile(ext: "bin", data: Data([0xC3, 0x28, 0xA0, 0xA1, 0xE2, 0x28, 0xA1, 0xF0, 0x28, 0x8C, 0xBC])) { bin in
                #expect(RichEditorView.Object.Attachment(file: bin, storage: storage) == nil)
                let files = try FileManager.default.contentsOfDirectory(at: storage.storageDir, includingPropertiesForKeys: nil)
                #expect(files.isEmpty)
            }
        }
        let oversizedStorage = TemporaryStorage(id: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: oversizedStorage.storageDir) }
        let (e, s) = makeEditor()
        e.storage = oversizedStorage
        let oversizedURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
        FileManager.default.createFile(atPath: oversizedURL.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: oversizedURL) }
        let handle = try FileHandle(forWritingTo: oversizedURL)
        try handle.truncate(atOffset: UInt64(RichEditorView.Object.Attachment.maxTextBytes) + 1)
        try handle.close()
        await e.processFileSerialized(oversizedURL, cleanupDir: nil, into: oversizedStorage)
        #expect(s.errors == [String(localized: "Text too long.")] && e.collectObject().attachments.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: oversizedStorage.storageDir, includingPropertiesForKeys: nil)
        #expect(files.isEmpty)
    }

    @Test
    func richEditor_visualInputHintSendButtonSubmitAndIconButton() {
        let (noModel, noModelSpy) = makeEditor()
        withExtendedLifetime(noModelSpy) {
            noModel.updateModelinfoFile(postUpdate: false)
            noModel.attachmentsBar.insert(item: makeAttachment(type: .image))
            #expect(!noModel.visualInputHint.isActive && noModel.inputEditor.sendButton.isEnabled)
        }

        let (editor, spy) = makeEditor(model: "text-only", vision: ["vision"])
        editor.updateModelinfoFile(postUpdate: false)
        let sendButton = editor.inputEditor.sendButton
        #expect(sendButton.isEnabled && sendButton.isAccessibilityElement && sendButton.accessibilityTraits.contains(.button) && sendButton.accessibilityLabel == String(localized: "Send"))

        editor.attachmentsBar.insert(item: makeAttachment(type: .text, name: "notes.txt", text: "notes"))
        #expect(!editor.visualInputHint.isActive && editor.visualInputHint.heightPublisher.value == 0)

        let image = makeAttachment(type: .image)
        editor.attachmentsBar.insert(item: image)
        #expect(editor.visualInputHint.isActive && editor.visualInputHint.label.text == RichEditorDelegateSpy.visualHint && editor.visualInputHint.heightPublisher.value > 0 && !sendButton.isEnabled && sendButton.accessibilityTraits.contains(.notEnabled))

        spy.modelIdentifier = "vision"
        editor.updateModelinfoFile(postUpdate: false)
        #expect(!editor.visualInputHint.isActive && sendButton.isEnabled && !sendButton.accessibilityTraits.contains(.notEnabled))

        spy.modelIdentifier = "text-only"
        editor.updateModelinfoFile(postUpdate: false)
        #expect(editor.visualInputHint.isActive && !sendButton.isEnabled)

        editor.attachmentsBar.delete(itemIdentifier: image.id)
        #expect(!editor.visualInputHint.isActive && editor.visualInputHint.heightPublisher.value == 0 && sendButton.isEnabled)

        let previous = EditorBehavior.useConfirmationOnSend
        defer { EditorBehavior.useConfirmationOnSend = previous }
        EditorBehavior.useConfirmationOnSend = false

        let (sub, subSpy) = makeEditor(model: "text-only", vision: ["vision"])
        sub.updateModelinfoFile(postUpdate: false)
        sub.inputEditor.set(text: "look")
        sub.attachmentsBar.insert(item: makeAttachment(type: .image))
        let input = sub.inputEditor
        sub.submitValues()
        input.sendButton.tapAction()
        input.textView.onReturnKeyPressed()
        input.textView.onCommandReturnKeyPressed()
        _ = input.textView(input.textView, shouldChangeTextIn: NSRange(), replacementText: "\n")
        #expect(subSpy.submittedObjects.isEmpty && subSpy.errors.isEmpty && sub.isUserInteractionEnabled && sub.collectObject().text == "look" && sub.collectObject().attachments.count == 1)

        subSpy.modelIdentifier = "vision"
        sub.updateModelinfoFile(postUpdate: false)
        input.textView.onReturnKeyPressed()
        #expect(subSpy.submittedObjects.count == 1 && subSpy.submittedObjects.first?.attachments.count == 1)

        let (recheck, recheckSpy) = makeEditor(model: "vision", vision: ["vision"])
        recheck.updateModelinfoFile(postUpdate: false)
        recheck.inputEditor.set(text: "look")
        recheck.attachmentsBar.insert(item: makeAttachment(type: .image))
        #expect(recheck.inputEditor.sendButton.isEnabled)
        recheckSpy.modelIdentifier = "text-only"
        recheck.submitValues()
        #expect(recheckSpy.submittedObjects.isEmpty && recheck.visualInputHint.isActive && !recheck.inputEditor.sendButton.isEnabled)
        recheckSpy.modelIdentifier = "vision"
        recheck.submitValues()
        #expect(recheckSpy.submittedObjects.count == 1 && !recheck.visualInputHint.isActive && recheck.inputEditor.sendButton.isEnabled)

        let button = IconButton(icon: "send")
        var tapCount = 0
        button.tapAction = { tapCount += 1 }
        let tap = NSSelectorFromString("buttonAction")
        button.isEnabled = false
        button.perform(tap)
        #expect(tapCount == 0)
        button.isEnabled = true
        button.perform(tap)
        #expect(tapCount == 1)
    }
}

@MainActor
struct QuickSettingBarTerminateTests {
    private func makeBar(overflowing: Bool = false) -> QuickSettingBar {
        let bar = QuickSettingBar()
        bar.translatesAutoresizingMaskIntoConstraints = true
        bar.frame = CGRect(x: 0, y: 0, width: overflowing ? 200 : 600, height: 40)
        bar.setModelName(overflowing ? String(repeating: "Long Model Name ", count: 4) : "Model")
        bar.layoutIfNeeded()
        return bar
    }

    private func relayout(_ view: UIView) {
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    @Test
    func terminateButton_layoutTapOnceAndOverflowScrolling() {
        let bar = makeBar()
        let (modelWidth, toolsWidth) = (bar.modelPicker.bounds.width, bar.toolsToggle.bounds.width)
        #expect(bar.terminateButton.isHidden && !bar.isTerminateVisible && bar.scrollView.contentSize.width == bar.toolsToggle.frame.maxX)

        var cancelCount = 0
        bar.terminateAction = { cancelCount += 1 }
        bar.setTerminateVisible(true, animated: false)
        #expect(!bar.terminateButton.isHidden && bar.terminateButton.frame.minX == bar.toolsToggle.frame.maxX + 10 && bar.modelPicker.bounds.width == modelWidth && bar.toolsToggle.bounds.width == toolsWidth && bar.scrollView.frame.midX == bar.bounds.midX)

        bar.terminateButton.actionBlock()
        bar.terminateButton.actionBlock()
        #expect(cancelCount == 1 && !bar.terminateButton.isEnabled)
        bar.setTerminateVisible(false, animated: false)
        bar.setTerminateVisible(true, animated: false)
        #expect(bar.terminateButton.isEnabled)

        let overflow = makeBar(overflowing: true)
        overflow.setTerminateVisible(true, animated: false)
        #expect(overflow.scrollView.contentOffset.x == overflow.scrollView.contentSize.width - overflow.scrollView.bounds.width && overflow.terminateButton.frame.maxX <= overflow.scrollView.contentOffset.x + overflow.scrollView.bounds.width)
        overflow.scrollView.contentOffset.x = 0
        relayout(overflow)
        #expect(overflow.scrollView.contentOffset.x == 0)

        let hideBar = makeBar(overflowing: true)
        hideBar.setTerminateVisible(true, animated: false)
        #expect(hideBar.scrollView.contentOffset.x > 0)
        hideBar.setTerminateVisible(false, animated: false)
        #expect(hideBar.scrollView.contentOffset.x == 0 && hideBar.terminateButton.isHidden)
        hideBar.scrollView.contentOffset.x = 40
        relayout(hideBar)
        #expect(hideBar.scrollView.contentOffset.x == 40)

        let switchBar = makeBar(overflowing: true)
        switchBar.scrollView.contentOffset.x = 40
        switchBar.setTerminateVisible(false, animated: false)
        #expect(switchBar.scrollView.contentOffset.x == 0)
    }

    @Test
    func terminateButton_animatedHideAndReversedDisappearance() async throws {
        try await withAsyncWindow(size: CGSize(width: 200, height: 200)) { window, _ in
            let bar = makeBar(overflowing: true)
            window.addSubview(bar)
            bar.setTerminateVisible(true, animated: false)
            #expect(bar.scrollView.contentOffset.x > 0)
            bar.setTerminateVisible(false)
            try await Task.sleep(for: .milliseconds(600))
            #expect(bar.scrollView.contentOffset.x == 0 && bar.terminateButton.isHidden)
        }
        try await withAsyncWindow(size: CGSize(width: 600, height: 200)) { window, _ in
            let bar = makeBar()
            window.addSubview(bar)
            bar.setTerminateVisible(true, animated: false)
            bar.setTerminateVisible(false)
            #expect(!bar.terminateButton.isHidden)
            bar.setTerminateVisible(true)
            try await Task.sleep(for: .milliseconds(600))
            #expect(bar.isTerminateVisible && !bar.terminateButton.isHidden && bar.terminateButton.alpha == 1 && bar.terminateButton.transform == .identity)
        }
    }
}
