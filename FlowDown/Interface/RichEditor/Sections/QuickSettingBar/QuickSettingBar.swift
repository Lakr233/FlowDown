import UIKit

class QuickSettingBar: EditorSectionView {
    private enum PendingScroll { case reveal, restore }

    private static let terminateHiddenScale = CGAffineTransform(scaleX: 0.92, y: 0.92)
    private static let defaultModelIcon = UIImage(named: "asterisk")?.withRenderingMode(.alwaysTemplate)

    static let toolsEnabledKey = "wiki.qaq.RichEditor.QuickSettingBar.toolsEnabled"
    static var toolsEnabledValue: Bool {
        get { UserDefaults.standard.bool(forKey: toolsEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: toolsEnabledKey) }
    }

    let scrollView = UIScrollView()
    let modelPicker = BlockButton(text: "", icon: "asterisk")
    let toolsToggle = BlockButton(text: NSLocalizedString("Tools", comment: ""), icon: "tools", isToggle: true)
    let terminateButton = BlockButton(text: NSLocalizedString("Terminate", comment: ""), icon: nil)
    lazy var buttons: [BlockButton] = [modelPicker, toolsToggle, terminateButton]

    var isTerminateVisible = false
    var terminateAction: () -> Void = {}
    private var terminateTransitionID = 0
    private var pendingScroll: PendingScroll?
    var modelIdentifier = ""
    var modelSupportsToolCall = false { didSet { applyLoadState() } }
    /// The models are loaded (Ato 6170): until they are at launch, the model button keeps its place and shows nothing,
    /// never "No Model", which is not known yet.
    var isModelLoaded = true { didSet { if oldValue != isModelLoaded { applyLoadState(animated: true) } } }
    /// The tools are loaded: until they are (and the models), the tools button keeps its place and shows nothing, never
    /// struck through for a model that is not known yet.
    var areToolsLoaded = true { didSet { if oldValue != areToolsLoaded { applyLoadState(animated: true) } } }
    private var showsTools: Bool { isModelLoaded && areToolsLoaded }

    private func applyLoadState(animated: Bool = false) {
        toolsToggle.strikeThrough = showsTools && !modelSupportsToolCall
        modelPicker.isUserInteractionEnabled = isModelLoaded
        toolsToggle.isUserInteractionEnabled = showsTools
        let change = { [self] in
            modelPicker.alpha = isModelLoaded ? 1 : 0
            toolsToggle.alpha = showsTools ? 1 : 0
        }
        if animated, window != nil { UIView.animate(withDuration: 0.2, animations: change) } else { change() }
    }

    var isOpen = true {
        didSet {
            heightPublisher.send(computedHeight)
            doWithAnimation { self.setNeedsLayout() }
        }
    }

    private var computedHeight: CGFloat { isOpen ? (buttons.filter { !$0.isHidden }.map(\.intrinsicContentSize.height).max() ?? 0) : 0 }
    private var editor: RichEditorView? { ancestor(of: RichEditorView.self) }

    override func initializeViews() {
        super.initializeViews()
        scrollView.clipsToBounds = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        addSubview(scrollView)
        buttons.forEach(scrollView.addSubview)

        toolsToggle.onValueChanged = { [weak self] in self?.editor?.handleToolsToggleChanged() }
        toolsToggle.accessibilityLabel = String(localized: "Tools")
        terminateButton.iconView.image = UIImage(systemName: "stop.circle")?.withRenderingMode(.alwaysTemplate)
        terminateButton.isAccessibilityElement = true
        terminateButton.accessibilityLabel = NSLocalizedString("Terminate", comment: "")
        terminateButton.accessibilityTraits = .button
        terminateButton.isHidden = true
        terminateButton.actionBlock = { [weak self] in
            guard let self, isTerminateVisible, terminateButton.isEnabled else { return }
            setTerminateInteractive(false)
            terminateAction()
        }

        setModelName(nil)
        MenuHost.attachDeferredButtonMenu(to: modelPicker) { [weak self] in
            guard let self else { return [] }
            scrollView.doWithAnimation { self.scrollView.contentOffset.x = 0 }
            return editor?.delegate?.onRichEditorBuildModelSelectionMenu { [weak self] in
                self?.editor?.updateModelinfoFile()
            } ?? []
        }

        toolsToggle.isOn = Self.toolsEnabledValue
        MenuHost.attachDeferredButtonMenu(to: toolsToggle) { [weak self] in
            self?.buildToolsMenuElements() ?? []
        }
        heightPublisher.send(computedHeight)
        updateToolCallAvailability(false)
    }

    private func buildToolsMenuElements() -> [UIMenuElement] {
        editor?.delegate?.onRichEditorBuildAlternativeToolsMenu(
            isEnabled: toolsToggle.isOn,
            requestReload: { [weak self] input in
                self?.reloadToolsState(input)
            },
        ) ?? []
    }

    func reloadToolsState(_ input: Bool) {
        Self.toolsEnabledValue = input
        toolsToggle.isOn = input
        MenuHost.refreshVisibleButtonMenu(on: toolsToggle) { [weak self] in
            self?.buildToolsMenuElements() ?? []
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        alpha = isOpen ? 1 : 0
        if isOpen { layoutButtons() }
        let contentWidth = scrollView.contentSize.width
        scrollView.frame = contentWidth < bounds.width
            ? CGRect(x: (bounds.width - contentWidth) / 2, y: 0, width: contentWidth, height: bounds.height)
            : bounds
        if isOpen { updateScrollOffsetAfterLayout() }
    }

    private func layoutButtons() {
        for button in buttons where button !== terminateButton { button.transform = .identity }
        let visible = buttons.filter { $0 === terminateButton ? isTerminateVisible : !$0.isHidden }
        var x = horizontalAdjustment
        for button in visible {
            let size = button.intrinsicContentSize
            assert(size.width > 0 && size.height > 0)
            place(button, x: x, size: size)
            x += size.width + 10
        }
        scrollView.contentSize = CGSize(width: (visible.isEmpty ? 0 : x - 10) + horizontalAdjustment, height: height)
    }

    private func place(_ button: BlockButton, x: CGFloat, size: CGSize) {
        let center = CGPoint(x: x + size.width / 2, y: size.height / 2)
        let isFirst = button.bounds.isEmpty
        UIView.performWithoutAnimation {
            button.bounds = CGRect(origin: .zero, size: size)
            if isFirst { button.center = center }
            button.layoutIfNeeded()
        }
        if !isFirst { button.center = center }
    }

    func setModelName(_ name: String?, icon: UIImage? = nil) {
        defer { setNeedsLayout() }
        modelPicker.iconView.image = icon?.withRenderingMode(.alwaysTemplate) ?? Self.defaultModelIcon
        let displayText = (name?.isEmpty == false) ? name : NSLocalizedString("No Model", comment: "")
        modelPicker.textLabel.text = displayText
        modelPicker.accessibilityLabel = displayText ?? String(localized: "Model")
    }

    func updateToolCallAvailability(_ availability: Bool) {
        modelSupportsToolCall = availability
        toolsToggle.isOn = availability && Self.toolsEnabledValue
    }

    func scrollToAfterModelItem() {
        scrollView.doWithAnimation { [self] in
            scrollView.contentOffset.x = max(0, min(modelPicker.frame.maxX + 10, scrollView.contentSize.width - scrollView.frame.width))
        }
    }

    func setTerminateVisible(_ visible: Bool, animated: Bool = true) {
        let changed = visible != isTerminateVisible
        guard changed || !animated else { return }
        terminateTransitionID += 1
        let transitionID = terminateTransitionID

        guard animated, isOpen, window != nil, bounds.width > 0 else {
            isTerminateVisible = visible
            setTerminateInteractive(visible)
            pendingScroll = visible ? (changed ? .reveal : nil) : .restore
            buttons.forEach { $0.layer.removeAllAnimations() }
            scrollView.layer.removeAllAnimations()
            UIView.performWithoutAnimation {
                terminateButton.transform = .identity
                terminateButton.alpha = 1
                terminateButton.isHidden = !visible
                setNeedsLayout()
                layoutIfNeeded()
            }
            return
        }

        layoutIfNeeded()
        isTerminateVisible = visible
        setTerminateInteractive(visible)
        pendingScroll = visible ? .reveal : .restore
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if visible, terminateButton.isHidden {
            let previous = buttons.last { $0 !== terminateButton && !$0.isHidden }
            let x = previous.map { $0.center.x + $0.bounds.width / 2 + 10 } ?? horizontalAdjustment
            UIView.performWithoutAnimation {
                terminateButton.transform = .identity
                place(terminateButton, x: x, size: terminateButton.intrinsicContentSize)
                terminateButton.alpha = 0
                terminateButton.transform = reduceMotion ? .identity : Self.terminateHiddenScale
                terminateButton.isHidden = false
            }
        }
        if reduceMotion {
            UIView.performWithoutAnimation {
                terminateButton.transform = .identity
                setNeedsLayout()
                layoutIfNeeded()
            }
        }

        let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        let animations = { [self] in
            terminateButton.alpha = visible ? 1 : 0
            if !reduceMotion {
                terminateButton.transform = visible ? .identity : Self.terminateHiddenScale
                setNeedsLayout()
                layoutIfNeeded()
            }
        }
        let completion: (Bool) -> Void = { [weak self] _ in
            guard let self, transitionID == terminateTransitionID, !isTerminateVisible else { return }
            terminateButton.isHidden = true
            terminateButton.transform = .identity
        }
        if reduceMotion {
            UIView.animate(withDuration: 0.15, delay: 0, options: options.union(.curveLinear), animations: animations, completion: completion)
        } else {
            UIView.animate(springDuration: visible ? 0.38 : 0.3, bounce: 0, initialSpringVelocity: 0, delay: 0, options: options, animations: animations, completion: completion)
        }
    }

    private func updateScrollOffsetAfterLayout() {
        let pending = pendingScroll
        pendingScroll = nil
        guard !(scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating) else { return }
        let maxOffset = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let target: CGFloat = switch pending {
        case .reveal: maxOffset
        case .restore: 0
        case nil: min(max(scrollView.contentOffset.x, 0), maxOffset)
        }
        if scrollView.contentOffset.x != target { scrollView.contentOffset.x = target }
    }

    private func setTerminateInteractive(_ interactive: Bool) {
        terminateButton.isEnabled = interactive
        terminateButton.isUserInteractionEnabled = interactive
    }
}
