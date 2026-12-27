import UIKit

final class DropView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point) else { return super.hitTest(point, with: event) }
        guard let event, NSStringFromClass(type(of: event)) == "UIDragEvent" else { return nil }
        return self
    }
}

class RichEditorView: EditorSectionView {
    nonisolated static let temporaryStorage = FileManager.default.temporaryDirectory.appendingPathComponent("RichEditor.TemporaryStorage")
    static var didRequestAutomaticModelSelection = false

    var storage = TemporaryStorage(id: "-1")
    let importQueue = MenuSerialImportQueue()
    /// Photos chosen and not in a draft yet, of whichever conversation they were chosen in.
    var loadingPhotos: [LoadingPhoto] = []
    /// The last photo loading in the open conversation has arrived, failed or been removed.
    var onPhotosLoaded: (() -> Void)?
    var activeDropInteractions: Set<ObjectIdentifier> = []
    let attachmentsBar = AttachmentsBar()
    let inputEditor = InputEditor()
    let visualInputHint = VisualInputHintBar()
    let toolsChangeHint = ToolsChangeHintView()
    let quickSettingBar = QuickSettingBar()
    let controlPanel = ControlPanel()
    let toolApproval = ToolApprovalSection()

    let shadowContainer = UIView()
    private(set) var colorfulShadow: ColorfulShadowView?
    private var glassEffectView: UIVisualEffectView?
    let dropContainer = DropView()
    private let attachmentSeparator = UIView()
    private lazy var sectionSubviews: [EditorSectionView] = [attachmentsBar, inputEditor, visualInputHint, quickSettingBar, controlPanel]

    let spacing: CGFloat = 10
    weak var delegate: Delegate?
    var objectTransactionInProgress = false
    /// Tracks the last non-ready tool state alerted for the current draft so Send only re-alerts if state changes.
    var lastAlertedLargeTextToolState: LargeTextAttachmentToolState?
    /// Test hook overriding `AlertViewController` presentation for deterministic unit tests.
    var largeTextToolAlertPresenter: (@MainActor (LargeTextAttachmentToolState) async -> LargeTextToolAlertOutcome)?
    /// Shared lock preventing import-time and send-time `"Cannot Read Full File"` alerts from stacking or
    /// letting Send bypass an active/queued import alert.
    var isPresentingLargeTextToolAlert = false
    var isLargeTextSendPending = false
    private lazy var editorHeightConstraint: NSLayoutConstraint = {
        let constraint = heightAnchor.constraint(equalToConstant: 0)
        constraint.priority = .defaultHigh
        constraint.isActive = true
        return constraint
    }()

    var cardFillColor: UIColor? {
        didSet {
            applyShadowStyle()
            toolsChangeHint.fillColor = cardFillColor ?? .background
        }
    }

    var handlerColor = UIColor { $0.userInterfaceStyle == .light ? .white : .gray.withAlphaComponent(0.1) } {
        didSet { applyShadowStyle() }
    }

    private var usesGlassCard: Bool {
        #if !targetEnvironment(macCatalyst)
            if #available(iOS 26, *) { return true }
        #endif
        return false
    }

    required init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func initializeViews() {
        super.initializeViews()
        if !usesGlassCard {
            let shadow = ColorfulShadowView()
            colorfulShadow = shadow
            addSubview(shadow)
        }
        shadowContainer.backgroundColor = handlerColor
        addSubview(shadowContainer)
        #if !targetEnvironment(macCatalyst)
            if #available(iOS 26, *) {
                let glass = UIGlassEffect()
                glass.isInteractive = true
                let effectView = UIVisualEffectView(effect: glass)
                effectView.clipsToBounds = true
                addSubview(effectView)
                glassEffectView = effectView
            }
        #endif
        for view in [shadowContainer, glassEffectView, dropContainer].compactMap(\.self) {
            view.layer.cornerRadius = 16
            view.layer.cornerCurve = .continuous
        }
        applyShadowStyle()

        dropContainer.clipsToBounds = true
        dropContainer.backgroundColor = .clear
        dropContainer.addInteraction(UIDropInteraction(delegate: self))
        attachmentSeparator.backgroundColor = .gray.withAlphaComponent(0.25)

        sectionSubviews.forEach(addSubview)
        [toolApproval, attachmentSeparator, toolsChangeHint, dropContainer].forEach(addSubview)
        quickSettingBar.horizontalAdjustment = spacing

        Task { @MainActor in
            updateModelinfoFile()
            restoreEditorStatusIfPossible()
        }
        heightPublisher.dropFirst().removeDuplicates().ensureMainThread()
            .sink { [weak self] in self?.updateHeightConstraint($0) }
            .store(in: &cancellables)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let presentingApproval = toolApproval.isPresenting
        for subview in sectionSubviews {
            let visible = (subview as? VisualInputHintBar)?.isActive ?? (subview === quickSettingBar ? quickSettingBar.isOpen : true)
            subview.alpha = presentingApproval || !visible ? 0 : 1
            subview.isUserInteractionEnabled = !presentingApproval
            subview.accessibilityElementsHidden = presentingApproval
        }
        dropContainer.isUserInteractionEnabled = !presentingApproval
        toolsChangeHint.alpha = presentingApproval ? 0 : 1
        toolsChangeHint.accessibilityElementsHidden = presentingApproval
        if presentingApproval {
            attachmentSeparator.alpha = 0
            toolApproval.frame = CGRect(x: spacing, y: spacing, width: bounds.width - spacing * 2, height: toolApproval.heightPublisher.value)
            layoutCardChrome(frame: toolApproval.frame)
            heightPublisher.send(toolApproval.frame.maxY + spacing)
            return
        }

        var y = spacing
        var finalHeight: CGFloat = 0
        for subview in sectionSubviews {
            let height = max(0, subview.heightPublisher.value)
            let adjust = subview.horizontalAdjustment
            subview.frame = CGRect(x: spacing - adjust, y: y, width: bounds.width - spacing * 2 + adjust * 2, height: height)
            if height > 0 {
                finalHeight = subview.frame.maxY
                y = finalHeight + spacing
            }
        }

        let hasAttachments = attachmentsBar.heightPublisher.value > 0
        attachmentSeparator.alpha = hasAttachments ? 1 : 0
        let cardFrame = hasAttachments
            ? CGRect(x: spacing, y: attachmentsBar.frame.minY, width: bounds.width - spacing * 2, height: inputEditor.frame.maxY - attachmentsBar.frame.minY)
            : inputEditor.frame
        layoutCardChrome(frame: cardFrame)

        attachmentSeparator.frame = CGRect(x: cardFrame.minX, y: inputEditor.frame.minY - 0.5, width: cardFrame.width, height: 1)
        let hintSize = toolsChangeHint.preferredSize(maxWidth: cardFrame.width)
        toolsChangeHint.bounds = CGRect(origin: .zero, size: hintSize)
        toolsChangeHint.center = CGPoint(x: cardFrame.midX, y: cardFrame.minY - ToolsChangeHintView.gapAboveInput - hintSize.height / 2)
        toolApproval.frame = cardFrame
        heightPublisher.send(finalHeight + spacing)
    }

    private func layoutCardChrome(frame: CGRect) {
        shadowContainer.frame = frame
        dropContainer.frame = frame
        glassEffectView?.frame = usesGlassCard ? frame : .zero
        if usesGlassCard {
            colorfulShadow?.frame = .zero
        } else if let colorfulShadow {
            let padding: CGFloat = 16
            colorfulShadow.frame = frame.insetBy(dx: -padding, dy: -padding)
            colorfulShadow.updateGeometry(.init(innerRect: CGRect(x: padding, y: padding, width: frame.width, height: frame.height), cornerRadius: shadowContainer.layer.cornerRadius, blur: 8))
        }
    }

    func showToolApproval(_ request: ModelToolApprovalRequest?) {
        guard toolApproval.request != request else { return }
        if request != nil {
            inputEditor.textView.resignFirstResponder()
            controlPanel.close()
            if toolApproval.bounds.width <= 0 { toolApproval.frame.size.width = bounds.width - spacing * 2 }
        }
        let update = { [self] in
            toolApproval.show(request)
            setNeedsLayout()
        }
        if window != nil, !UIAccessibility.isReduceMotionEnabled {
            doWithAnimation(update)
        } else {
            UIView.performWithoutAnimation {
                update()
                layoutIfNeeded()
            }
        }
    }

    private func updateHeightConstraint(_ height: CGFloat) {
        guard editorHeightConstraint.constant != height else { return }
        editorHeightConstraint.constant = height
        parentViewController?.view.layoutIfNeeded()
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !Self.didRequestAutomaticModelSelection else { return }
        Self.didRequestAutomaticModelSelection = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            self.delegate?.onRichEditorRequestAutomaticModelSelection()
        }
    }

    func focus() { inputEditor.textView.becomeFirstResponder() }

    private func applyShadowStyle() {
        shadowContainer.backgroundColor = cardFillColor ?? (usesGlassCard ? .clear : handlerColor)
        colorfulShadow?.isHidden = usesGlassCard
        glassEffectView?.isHidden = !usesGlassCard
    }

    func prepareForReuse() {
        quickSettingBar.setTerminateVisible(false, animated: false)
        storage = TemporaryStorage(id: "-1")
        lastAlertedLargeTextToolState = nil
        resetValues()
        showLoadingPhotos()
        updateModelinfoFile()
    }

    func use(identifier: String) {
        storage = TemporaryStorage(id: identifier)
        lastAlertedLargeTextToolState = nil
        objectTransactionInProgress = true
        // The menus switch without `prepareForReuse()`: what is still here belongs to the conversation that was left.
        resetValues()
        updateModelinfoFile(postUpdate: false)
        objectTransactionInProgress = false
        restoreEditorStatusIfPossible()
        // After the draft is back: what this publishes is stored as the draft.
        showLoadingPhotos()
    }

    func setProcessingMode(_ isProcessing: Bool, animated: Bool = true) {
        colorfulShadow?.mode = isProcessing ? .appleIntelligence : .idle
        quickSettingBar.setTerminateVisible(isProcessing, animated: animated)
    }

    func collectObject() -> Object {
        Object(
            text: (inputEditor.textView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: Array(attachmentsBar.attachments.values),
            options: [.storagePrefix: .url(storage.storageDir), .modelIdentifier: .string(quickSettingBar.modelIdentifier), .tools: .bool(quickSettingBar.toolsToggle.isOn)],
        )
    }

    var hasUnsentContent: Bool { !collectObject().hasEmptyContent || !attachmentsBar.loadingIDs.isEmpty }

    func resetValues() {
        lastAlertedLargeTextToolState = nil
        inputEditor.set(text: "")
        #if !targetEnvironment(macCatalyst)
            inputEditor.endEditing(true)
        #endif
        attachmentsBar.deleteAllItems()
        controlPanel.close()
        inputEditor.isControlPanelOpened = false
        toolsChangeHint.setActive(false, text: "")
        setNeedsLayout()
        publishNewEditorStatus()
    }

    func submitValues() {
        guard !isLargeTextSendPending, !isPresentingLargeTextToolAlert else { return }
        updateVisualInputHint()
        guard !visualInputHint.isActive, attachmentsBar.loadingIDs.isEmpty else { return }
        var object = collectObject()
        if object.text.isEmpty, !object.attachments.isEmpty {
            object.text = String(localized: "Attached \(object.attachments.count) Documents")
        }
        guard !object.hasEmptyContent else { return }

        let hasTruncatedText = object.attachments.contains(where: \.hasReadableFullTextOriginal)
        let toolState = currentLargeTextToolState
        if hasTruncatedText, toolState.needsAlert, toolState != lastAlertedLargeTextToolState {
            let expectedStorageID = storage.id
            isLargeTextSendPending = true
            isUserInteractionEnabled = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isLargeTextSendPending = false }
                let outcome = await self.presentLargeTextToolAlert(for: toolState)
                guard self.storage.id == expectedStorageID else {
                    self.isUserInteractionEnabled = true
                    return
                }
                switch outcome {
                case .enabledTools:
                    self.applyLargeTextToolEnablement(for: toolState)
                    self.lastAlertedLargeTextToolState = nil
                    object.options[.tools] = .bool(self.quickSettingBar.toolsToggle.isOn)
                case .sendExcerptOnly, .acknowledged:
                    self.lastAlertedLargeTextToolState = toolState
                }
                self.completeSubmit(object: object)
            }
            return
        }
        completeSubmit(object: object)
    }

    private func completeSubmit(object: Object) {
        // What a Shortcut asked to send goes out with this.
        ShortcutPendingSendCoordinator.shared.consumePendingSend(for: storage.id)
        endEditing(true)
        isUserInteractionEnabled = false
        delegate?.onRichEditorSubmit(object: object) { success in
            Task { @MainActor in
                self.isUserInteractionEnabled = true
                if success {
                    self.resetValues()
                    self.storage.removeAll()
                }
            }
        }
    }

    static func scriptTool() -> (any ConfigurableModelTool)? {
        ModelToolsManager.shared.tools.first(where: { $0 is MTFlowDownScriptTool })
    }

    var currentLargeTextToolState: LargeTextAttachmentToolState {
        LargeTextAttachmentToolState.evaluate(
            modelSupportsTools: currentModelSupportsToolCall,
            toolsToggleIsOn: quickSettingBar.toolsToggle.isOn,
            advancedFeaturesEnabled: Self.scriptTool()?.isEnabled ?? false,
        )
    }

    func applyLargeTextToolEnablement(for state: LargeTextAttachmentToolState) {
        if state.enablesAdvancedFeatures {
            Self.scriptTool()?.isEnabled = true
        }
        if state.enablesToolsToggle {
            quickSettingBar.reloadToolsState(true)
        } else if state.enablesAdvancedFeatures {
            quickSettingBar.reloadToolsState(quickSettingBar.toolsToggle.isOn)
        }
        publishNewEditorStatus()
    }

    func publishNewEditorStatus() {
        assert(Thread.isMainThread)
        let object = collectObject()
        guard !objectTransactionInProgress else { return }
        objectTransactionInProgress = true
        defer { objectTransactionInProgress = false }
        delegate?.onRichEditorUpdateObject(object: object)
    }

    func restoreEditorStatusIfPossible() {
        assert(Thread.isMainThread)
        guard let object = delegate?.onRichEditorRequestObjectForRestore() else { return }
        objectTransactionInProgress = true
        defer { objectTransactionInProgress = false }
        resetValues()
        refill(withText: object.text.trimmingCharacters(in: .whitespacesAndNewlines), attachments: object.attachments)
    }

    public func refill(withText text: String, attachments: [Object.Attachment]) {
        inputEditor.set(text: text)
        attachmentsBar.deleteAllItems()
        attachments.forEach(attachmentsBar.insert(item:))
    }

    func updateModelinfoFile(postUpdate: Bool = true) {
        let name = delegate?.onRichEditorRequestCurrentModelName()
        let icon = delegate?.onRichEditorRequestCurrentModelIcon()
        UIView.performWithoutAnimation {
            quickSettingBar.setModelName(name, icon: icon)
            quickSettingBar.layoutIfNeeded()
        }
        quickSettingBar.modelIdentifier = delegate?.onRichEditorRequestCurrentModelIdentifier() ?? ""
        quickSettingBar.updateToolCallAvailability(currentModelSupportsToolCall)
        updateVisualInputHint()
        if postUpdate { delegate?.onRichEditorUpdateObject(object: collectObject()) }
    }

    func updateVisualInputHint() {
        let hint = delegate?.onRichEditorVisualInputHint(
            attachments: Array(attachmentsBar.attachments.values),
            modelIdentifier: delegate?.onRichEditorRequestCurrentModelIdentifier() ?? "",
        )
        let becameVisible = visualInputHint.setActive(hint != nil, text: hint ?? "")
        inputEditor.sendButton.isEnabled = !visualInputHint.isActive && attachmentsBar.loadingIDs.isEmpty
        if becameVisible, let hint { UIAccessibility.post(notification: .announcement, argument: hint) }
    }

    func showToolsChangeHint(_ text: String) {
        if toolsChangeHint.setActive(true, text: text) { UIAccessibility.post(notification: .announcement, argument: text) }
    }

    func handleTextChanged(_ text: String) {
        dropContainer.backgroundColor = .clear
        publishNewEditorStatus()
        if text.isEmpty { controlPanel.close() }
    }

    func handleToolsToggleChanged() {
        publishNewEditorStatus()
        guard quickSettingBar.toolsToggle.isOn, !currentModelSupportsToolCall else { return }
        quickSettingBar.toolsToggle.isOn = false
        parentViewController?.presentOKAlert(title: "Error", message: "This model does not support tool call or no model is selected.")
    }

    var currentModelSupportsToolCall: Bool {
        delegate?.onRichEditorRequestCurrentModelIdentifier().flatMap { delegate?.onRichEditorCheckIfModelSupportsToolCall($0) } ?? false
    }

    @objc private func applicationWillResignActive() { parentViewController?.view.endEditing(true) }
}

extension RichEditorView {
    /// A photo on its way into the draft of the conversation it was chosen in.
    struct LoadingPhoto: Identifiable {
        let id = UUID()
        let target: TemporaryStorage
        var progress: Progress?
    }

    protocol Delegate: AnyObject {
        func onRichEditorSubmit(object: Object, completion: @escaping (Bool) -> Void)
        func onRichEditorError(_ error: String)
        func onRichEditorVisualInputHint(attachments: [Object.Attachment], modelIdentifier: String) -> String?
        func onRichEditorRequestObjectForRestore() -> Object?
        func onRichEditorUpdateObject(object: Object)
        func onRichEditorRequestAutomaticModelSelection()
        func onRichEditorRequestCurrentModelName() -> String?
        func onRichEditorRequestCurrentModelIcon() -> UIImage?
        func onRichEditorRequestCurrentModelIdentifier() -> String?
        func onRichEditorBuildModelSelectionMenu(completion: @escaping () -> Void) -> [UIMenuElement]
        func onRichEditorCheckIfModelSupportsToolCall(_ modelIdentifier: String) -> Bool
        func onRichEditorBuildAlternativeToolsMenu(isEnabled: Bool, requestReload: @escaping (Bool) -> Void) -> [UIMenuElement]
        func onRichEditorIsReadOnly() -> Bool
    }
}

extension RichEditorView.Delegate {
    func onRichEditorRequestCurrentModelIcon() -> UIImage? { nil }
    func onRichEditorIsReadOnly() -> Bool { false }
}
