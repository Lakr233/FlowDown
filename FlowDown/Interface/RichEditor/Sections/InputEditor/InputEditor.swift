import Combine
import UIKit

class InputEditor: EditorSectionView {
    enum LayoutStatus { case standard, preFocusText, editingText }

    private let font = UIFont.preferredFont(forTextStyle: .body)
    private let textHeight = CurrentValueSubject<CGFloat, Never>(0)
    private let padding: CGFloat = 10
    private let iconSide: CGFloat = 30
    private let elementClipper = UIView()

    #if targetEnvironment(macCatalyst)
        let bossButton = IconButton(icon: "attachment")
    #else
        let bossButton = IconButton(icon: "camera")
    #endif
    let textView = TextEditorView()
    let placeholderLabel = UILabel()
    let voiceButton = IconButton(icon: "mic")
    let moreButton = IconButton(icon: "plus.circle")
    let sendButton = IconButton(icon: "send")

    var isControlPanelOpened = false { didSet { moreButton.change(icon: isControlPanelOpened ? "x.circle" : "plus.circle") } }
    private var layoutStatus: LayoutStatus = .standard { didSet { if oldValue != layoutStatus { setNeedsLayout() } } }
    private var editor: RichEditorView? { ancestor(of: RichEditorView.self) }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func initializeViews() {
        super.initializeViews()
        NotificationCenter.default.addObserver(self, selector: #selector(updateReturnKeyType), name: .EditorBehaviorChanged, object: nil)
        elementClipper.clipsToBounds = true
        addSubview(elementClipper)
        [bossButton, textView, placeholderLabel, voiceButton, moreButton, sendButton].forEach(elementClipper.addSubview)

        bossButton.tapAction = { [weak self] in
            #if targetEnvironment(macCatalyst)
                self?.editor?.openFilePicker()
            #else
                self?.editor?.openCamera()
            #endif
        }
        bossButton.isAccessibilityElement = true
        bossButton.accessibilityTraits = .button
        #if targetEnvironment(macCatalyst)
            bossButton.accessibilityLabel = String(localized: "File")
        #else
            bossButton.accessibilityLabel = String(localized: "Camera")
        #endif
        voiceButton.tapAction = { [weak self] in self?.editor?.presentSpeechRecognition() }
        voiceButton.isAccessibilityElement = true
        voiceButton.accessibilityTraits = .button
        voiceButton.accessibilityLabel = String(localized: "Speech Recognition")
        moreButton.tapAction = { [weak self] in
            self?.isControlPanelOpened.toggle()
            self?.setNeedsLayout()
            self?.toggleMore()
        }
        moreButton.isAccessibilityElement = true
        moreButton.accessibilityTraits = .button
        moreButton.accessibilityLabel = String(localized: "More")
        sendButton.tapAction = { [weak self] in self?.editor?.submitValues() }
        sendButton.isAccessibilityElement = true
        sendButton.accessibilityTraits = .button
        sendButton.accessibilityLabel = String(localized: "Send")

        textView.font = font
        textView.delegate = self
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        textView.textColor = .label
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineBreakMode = .byTruncatingTail
        textView.textContainer.lineFragmentPadding = .zero
        textView.clipsToBounds = false
        textView.onReturnKeyPressed = { [weak self] in
            guard let self else { return }
            if EditorBehavior.useConfirmationOnSend { textView.insertText("\n") } else { sendButton.tapAction() }
        }
        textView.onCommandReturnKeyPressed = { [weak self] in self?.sendButton.tapAction() }
        textView.onImagePasted = { [weak self] in self?.editor?.process(image: $0) }

        placeholderLabel.text = NSLocalizedString("Type something...", comment: "")
        placeholderLabel.font = font
        placeholderLabel.textColor = .placeholderText

        textHeight.removeDuplicates()
            .compactMap { [weak self] h in self.map { max($0.textLayoutHeight(h), $0.iconSide) + $0.padding * 2 } }
            .ensureMainThread()
            .sink { [weak self] in self?.heightPublisher.send($0) }
            .store(in: &cancellables)
        updateTextHeight()
    }

    private func toggleMore() {
        editor?.endEditing(true)
        editor?.controlPanel.toggle()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        elementClipper.frame = bounds
        layoutControls()
        placeholderLabel.alpha = textView.text.isEmpty ? 1 : 0
    }

    func set(text: String) {
        textView.text = text
        placeholderLabel.alpha = text.isEmpty ? 1 : 0
        switchToRequiredStatus()
        updateTextHeight()
    }

    @objc func updateReturnKeyType() { textView.returnKeyType = EditorBehavior.useConfirmationOnSend ? .default : .send }
    private func textLayoutHeight(_ input: CGFloat) -> CGFloat { ceil(min(max(font.lineHeight, input), 200)) }

    private func switchToRequiredStatus() {
        assert(Thread.isMainThread)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(switchToRequiredStatusEx), object: nil)
        perform(#selector(switchToRequiredStatusEx), with: nil, afterDelay: 0.1)
    }

    @objc private func switchToRequiredStatusEx() {
        doWithAnimation { [self] in
            [bossButton, moreButton, sendButton, voiceButton].forEach { $0.transform = .identity }
            layoutStatus = !textView.text.isEmpty ? .editingText : (textView.isFirstResponder ? .preFocusText : .standard)
        }
    }

    private func layoutControls() {
        let rightX = bounds.width - padding - iconSide
        let bottomY = bounds.height - iconSide - padding
        let isEditing = layoutStatus == .editingText
        let isStandard = layoutStatus == .standard
        let trailingY = isEditing ? bottomY : padding

        [bossButton, moreButton, sendButton].forEach { $0.transform = .identity }
        bossButton.frame = CGRect(x: isStandard ? padding : -padding - iconSide, y: padding, width: iconSide, height: iconSide)
        bossButton.alpha = isStandard ? 1 : 0
        moreButton.frame = CGRect(x: rightX, y: trailingY, width: iconSide, height: iconSide)
        moreButton.alpha = isEditing ? 0 : 1

        let sendX: CGFloat = switch layoutStatus {
        case .editingText: rightX
        case .preFocusText: bounds.width + padding * 2
        case .standard: bounds.width + padding
        }
        sendButton.frame = CGRect(x: sendX, y: isStandard ? padding : bottomY, width: iconSide, height: iconSide)
        sendButton.alpha = isEditing ? 1 : 0
        voiceButton.frame = CGRect(x: rightX - iconSide - padding, y: trailingY, width: iconSide, height: iconSide)

        let textMinX = isStandard ? bossButton.frame.maxX + padding : padding
        let textH = textLayoutHeight(textHeight.value)
        textView.frame = CGRect(x: textMinX, y: (bounds.height - textH) / 2, width: voiceButton.frame.minX - textMinX - padding, height: textH)
        placeholderLabel.frame = textView.frame

        let shrink = CGAffineTransform(scaleX: 0.5, y: 0.5)
        if isEditing { moreButton.transform = shrink }
        if layoutStatus == .preFocusText { bossButton.transform = shrink }
        if !isEditing { sendButton.transform = shrink }
    }
}

extension InputEditor {
    class TextEditorView: UITextView {
        var onReturnKeyPressed: () -> Void = {}
        var onCommandReturnKeyPressed: () -> Void = {}
        var onImagePasted: (UIImage) -> Void = { _ in }

        init() { super.init(frame: .zero, textContainer: nil) }
        @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

        override var keyCommands: [UIKeyCommand]? {
            [
                UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(insertNewLine)),
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(returnPressed)),
                UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturnPressed)),
            ]
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            action == #selector(paste(_:)) ? true : super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            if let image = UIPasteboard.general.image {
                onImagePasted(image)
                return
            }
            if EditorBehavior.pasteLargeTextContentAsFile, let text = UIPasteboard.general.string, text.count > 512 {
                ancestor(of: RichEditorView.self)?.insertTextAttachment(content: text, preferredName: nil)
                return
            }
            super.paste(sender)
        }

        @objc private func insertNewLine() { insertText("\n") }
        @objc private func returnPressed() { onReturnKeyPressed() }
        @objc private func commandReturnPressed() { onCommandReturnKeyPressed() }
    }
}

extension InputEditor: UITextViewDelegate {
    private func syncTextState(_ text: String) {
        updateTextHeight()
        editor?.handleTextChanged(text)
        switchToRequiredStatus()
    }

    public func textViewDidBeginEditing(_ textView: UITextView) {
        editor?.quickSettingBar.scrollToAfterModelItem()
        editor?.controlPanel.close()
        syncTextState(textView.text)
    }

    public func textViewDidEndEditing(_ textView: UITextView) {
        textView.attributedText = NSAttributedString(string: textView.text ?? "", attributes: [.font: font, .foregroundColor: UIColor.label])
        syncTextState(textView.text)
    }

    /// Only for the person's own edits: a text that is still being written is not sent for a Shortcut.
    public func textViewDidChange(_ textView: UITextView) {
        if let editor { ShortcutPendingSendCoordinator.shared.consumePendingSend(for: editor.storage.id) }
        placeholderLabel.alpha = textView.text.isEmpty ? 1 : 0
        syncTextState(textView.text)
    }

    public func textView(_ textView: UITextView, editMenuForTextIn _: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: suggestedActions + [
            UIAction(title: String(localized: "Insert New Line")) { _ in textView.insertText("\n") },
            UIAction(title: String(localized: "Paste as Attachment"), attributes: UIPasteboard.general.hasStrings ? [] : [.disabled]) { [weak self] _ in
                self?.editor?.pasteAsAttachment()
            },
            UIAction(title: String(localized: "More")) { [weak self] _ in self?.toggleMore() },
        ])
    }

    public func textView(_ textView: UITextView, shouldChangeTextIn _: NSRange, replacementText text: String) -> Bool {
        #if !targetEnvironment(macCatalyst)
            if text == "\n", !EditorBehavior.useConfirmationOnSend {
                if sendButton.isEnabled { textView.resignFirstResponder() }
                editor?.submitValues()
                return false
            }
        #endif
        return true
    }

    private func updateTextHeight() {
        let measured = TextMeasurementHelper.shared.measureSize(of: textView.attributedText ?? NSAttributedString(), usingWidth: textView.frame.width).height
        doWithAnimation { self.textHeight.send(ceil(max(measured, self.font.lineHeight))) }
    }
}
