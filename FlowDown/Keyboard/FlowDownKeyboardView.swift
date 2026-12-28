import UIKit

/// The keyboard is 272 pt high in portrait (44 + 176 + 52) and 216 pt in landscape (40 + 128 + 48), in every state.
struct KeyboardLayoutMetrics: Equatable, Sendable {
    static let portraitTotalHeight: CGFloat = 272
    static let compactTotalHeight: CGFloat = 216

    let isCompactHeight: Bool

    var totalHeight: CGFloat { isCompactHeight ? Self.compactTotalHeight : Self.portraitTotalHeight }
    var topRowHeight: CGFloat { isCompactHeight ? 40 : 44 }
    var bottomRowHeight: CGFloat { isCompactHeight ? 48 : 52 }
    var circleSize: CGFloat { isCompactHeight ? 62 : 76 }
    /// From the circle to the middle of the caption.
    var captionOffset: CGFloat { isCompactHeight ? 17 : 29 }
}

enum KeyboardPalette {
    static let accent = UIColor(red: 0x41 / 255.0, green: 0xBE / 255.0, blue: 0xAB / 255.0, alpha: 1)

    static let keyFill = dynamic(
        light: .white,
        dark: UIColor(red: 0x4B / 255.0, green: 0x4B / 255.0, blue: 0x4F / 255.0, alpha: 1),
    )

    static let keyShadow = dynamic(
        light: UIColor(white: 0, alpha: 0.22),
        dark: UIColor(white: 0, alpha: 0.48),
    )

    static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
}

/// The whole keyboard: Tidy and Translate once there is text, the circle, and three keys. It has no background, so
/// the system keyboard shows through.
@MainActor
final class FlowDownKeyboardView: UIView {
    struct Callbacks {
        /// A finger touches the area around the circle.
        var onPress: () -> Void = {}
        /// It leaves again, after holding or right away.
        var onRelease: (_ wasHeld: Bool) -> Void = { _ in }
        /// VoiceOver and other assistive input activate the area without a press.
        var onActivate: () -> Void = {}
        var onCancel: () -> Void = {}
        var onTextAction: (KeyboardTextAction) -> Void = { _ in }
        var onUndo: () -> Void = {}
        var onSpace: () -> Void = {}
        var onDelete: () -> Void = {}
        var onReturn: () -> Void = {}
        var onNextKeyboard: () -> Void = {}
    }

    /// VoiceOver reads the circle and the text below it as one button.
    private final class Stage: UIView {
        var onActivate: () -> Void = {}

        override func accessibilityActivate() -> Bool {
            onActivate()
            return true
        }
    }

    static let holdDuration: TimeInterval = 0.45

    var callbacks = Callbacks()

    private(set) var metrics: KeyboardLayoutMetrics
    private var snapshot = KeyboardViewSnapshot()
    private var pressStartedAt: Date?
    private var deleteTimer: Timer?

    private let topRow = UIView()
    let cancelButton = UIButton(type: .system)
    private let actionStack = UIStackView()
    let tidyButton = UIButton(type: .system)
    let translateButton = UIButton(type: .system)
    let undoButton = UIButton(type: .system)
    private let actionSpinner = UIActivityIndicatorView(style: .medium)

    private let stage = Stage()
    private let ring = UIView()
    private let circle = UIView()
    private let symbol = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    let caption = UILabel()

    private let keyStack = UIStackView()
    let nextKeyboardKey = UIButton(type: .system)
    let spaceKey = UIButton(type: .system)
    let deleteKey = UIButton(type: .system)
    let returnKey = UIButton(type: .system)

    private lazy var totalHeight = heightAnchor.constraint(equalToConstant: 0)
    private lazy var topRowHeight = topRow.heightAnchor.constraint(equalToConstant: 0)
    private lazy var bottomRowHeight = keyStack.heightAnchor.constraint(equalToConstant: 0)
    private lazy var circleSize = circle.widthAnchor.constraint(equalToConstant: 0)
    private lazy var captionOffset = caption.centerYAnchor.constraint(equalTo: circle.bottomAnchor)

    /// What VoiceOver activates.
    var stageForAccessibility: UIView { stage }

    init(isCompactHeight: Bool = false) {
        metrics = KeyboardLayoutMetrics(isCompactHeight: isCompactHeight)
        super.init(frame: CGRect(x: 0, y: 0, width: 393, height: metrics.totalHeight))
        clipsToBounds = true
        setupTopRow()
        setupStage()
        setupKeys()
        setupConstraints()
        applyMetrics()
        applyKeyShadows()
        apply(snapshot: snapshot)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    deinit { deleteTimer?.invalidate() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: metrics.totalHeight)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopDeleting() }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { applyKeyShadows() }
        if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass {
            updateCompactHeight(traitCollection.verticalSizeClass == .compact)
        }
    }

    func updateCompactHeight(_ isCompact: Bool) {
        let updated = KeyboardLayoutMetrics(isCompactHeight: isCompact)
        guard updated != metrics else { return }
        metrics = updated
        applyMetrics()
        invalidateIntrinsicContentSize()
    }

    // MARK: - Content

    func apply(snapshot: KeyboardViewSnapshot) {
        let previous = self.snapshot
        self.snapshot = snapshot

        cancelButton.isHidden = !snapshot.showsCancel
        actionStack.isHidden = !snapshot.showsTextActions
        undoButton.isHidden = !snapshot.showsUndo
        applyWorkingAction()

        let isTranscribing = snapshot.state == .transcribing
        symbol.isHidden = isTranscribing
        let isRecording = snapshot.state == .recording
        symbol.image = UIImage(systemName: isRecording ? "stop.fill" : "mic.fill")
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: isRecording ? 23 : 28, weight: .medium)
        isTranscribing ? spinner.startAnimating() : spinner.stopAnimating()
        applyRing()

        caption.text = snapshot.caption
        stage.accessibilityLabel = snapshot.accessibilityLabel
        stage.accessibilityValue = snapshot.state == .recording ? snapshot.caption : nil
        if snapshot.state != .recording, let text = snapshot.caption, text != previous.caption, window != nil {
            UIAccessibility.post(notification: .announcement, argument: text)
        }

        nextKeyboardKey.isHidden = !snapshot.needsInputModeSwitchKey
        returnKey.setTitle(KeyboardStateMachine.returnKeyTitle(for: snapshot.returnKeyType), for: .normal)
        for key in [spaceKey, deleteKey, returnKey] { key.isEnabled = snapshot.areKeysEnabled }
        if !snapshot.areKeysEnabled { stopDeleting() }

        let hasNewButtons = (snapshot.showsCancel, snapshot.showsTextActions, snapshot.showsUndo)
            != (previous.showsCancel, previous.showsTextActions, previous.showsUndo)
        if hasNewButtons, window != nil { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
    }

    /// The tapped word turns into a spinner, the other one waits.
    private func applyWorkingAction() {
        let working: KeyboardTextAction? = if case let .editing(action) = snapshot.state { action } else { nil }
        for (button, action) in [(tidyButton, KeyboardTextAction.tidy), (translateButton, .translate)] {
            button.isEnabled = working == nil
            button.setTitleColor(working == action ? .clear : .tertiaryLabel, for: .disabled)
        }
        guard let working else {
            actionSpinner.stopAnimating()
            return
        }
        let button = working == .tidy ? tidyButton : translateButton
        if actionSpinner.superview !== button {
            actionSpinner.removeFromSuperview()
            button.addSubview(actionSpinner)
            NSLayoutConstraint.activate([
                actionSpinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                actionSpinner.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            ])
        }
        actionSpinner.startAnimating()
    }

    private func applyRing() {
        let isRecording = snapshot.state == .recording
        let scale = isRecording ? 1.18 + 0.14 * CGFloat(snapshot.audioLevel) : 1
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.ring.alpha = isRecording ? 1 : 0
            self.ring.transform = CGAffineTransform(scaleX: scale, y: scale)
        }
    }

    private func applyMetrics() {
        totalHeight.constant = metrics.totalHeight
        topRowHeight.constant = metrics.topRowHeight
        bottomRowHeight.constant = metrics.bottomRowHeight
        keyStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 6, trailing: 6)
        circleSize.constant = metrics.circleSize
        captionOffset.constant = metrics.captionOffset
        for view in [circle, ring] { view.layer.cornerRadius = metrics.circleSize / 2 }
    }

    private func applyKeyShadows() {
        let color = KeyboardPalette.keyShadow.resolvedColor(with: traitCollection).cgColor
        for key in [nextKeyboardKey, spaceKey, deleteKey, returnKey] { key.layer.shadowColor = color }
    }

    // MARK: - Views

    private func setupTopRow() {
        cancelButton.addAction(UIAction { [weak self] _ in self?.callbacks.onCancel() }, for: .touchUpInside)
        tidyButton.addAction(UIAction { [weak self] _ in self?.callbacks.onTextAction(.tidy) }, for: .touchUpInside)
        translateButton.addAction(UIAction { [weak self] _ in self?.callbacks.onTextAction(.translate) }, for: .touchUpInside)
        undoButton.addAction(UIAction { [weak self] _ in self?.callbacks.onUndo() }, for: .touchUpInside)
        for (button, title) in [
            (cancelButton, String(localized: "Cancel")),
            (tidyButton, String(localized: "Tidy")),
            (translateButton, String(localized: "Translate")),
            (undoButton, String(localized: "Undo")),
        ] {
            button.setTitle(title, for: .normal)
            button.setTitleColor(.label, for: .normal)
            button.titleLabel?.font = Self.font(size: 17)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.75
        }
        actionSpinner.color = .label
        actionSpinner.translatesAutoresizingMaskIntoConstraints = false

        actionStack.distribution = .fillEqually
        for button in [tidyButton, translateButton, undoButton] { actionStack.addArrangedSubview(button) }
        for button in [translateButton, undoButton] {
            let separator = UIView()
            separator.backgroundColor = .separator
            separator.isUserInteractionEnabled = false
            separator.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(separator)
            NSLayoutConstraint.activate([
                separator.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                separator.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                separator.widthAnchor.constraint(equalToConstant: 1),
                separator.heightAnchor.constraint(equalToConstant: 20),
            ])
        }
    }

    private func setupStage() {
        ring.backgroundColor = KeyboardPalette.accent.withAlphaComponent(0.3)
        circle.backgroundColor = KeyboardPalette.accent
        symbol.tintColor = .white
        symbol.contentMode = .center
        spinner.color = .white
        caption.font = Self.font(size: 13)
        caption.textColor = .secondaryLabel
        caption.textAlignment = .center
        caption.numberOfLines = 2

        stage.isAccessibilityElement = true
        stage.accessibilityTraits = .button
        stage.onActivate = { [weak self] in self?.callbacks.onActivate() }
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0
        stage.addGestureRecognizer(press)
    }

    private func setupKeys() {
        spaceKey.setTitle(String(localized: "Space"), for: .normal)
        deleteKey.setImage(UIImage(systemName: "delete.left"), for: .normal)
        deleteKey.accessibilityLabel = String(localized: "Delete")
        nextKeyboardKey.setImage(UIImage(systemName: "globe"), for: .normal)
        nextKeyboardKey.accessibilityLabel = String(localized: "Next Keyboard")
        for key in [nextKeyboardKey, spaceKey, deleteKey, returnKey] {
            key.backgroundColor = KeyboardPalette.keyFill
            key.tintColor = .label
            key.setTitleColor(.label, for: .normal)
            key.setTitleColor(.tertiaryLabel, for: .disabled)
            key.titleLabel?.font = Self.font(size: 16)
            key.titleLabel?.adjustsFontSizeToFitWidth = true
            key.titleLabel?.minimumScaleFactor = 0.75
            key.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 17), forImageIn: .normal)
            key.layer.cornerRadius = 9
            key.layer.shadowOpacity = 1
            key.layer.shadowOffset = CGSize(width: 0, height: 1)
            key.layer.shadowRadius = 0
            keyStack.addArrangedSubview(key)
        }
        keyStack.spacing = 6
        keyStack.isLayoutMarginsRelativeArrangement = true
        keyStack.insetsLayoutMarginsFromSafeArea = false

        nextKeyboardKey.addAction(UIAction { [weak self] _ in self?.callbacks.onNextKeyboard() }, for: .touchUpInside)
        spaceKey.addAction(UIAction { [weak self] _ in self?.callbacks.onSpace() }, for: .touchUpInside)
        returnKey.addAction(UIAction { [weak self] _ in self?.callbacks.onReturn() }, for: .touchUpInside)
        deleteKey.addAction(UIAction { [weak self] _ in self?.startDeleting() }, for: .touchDown)
        deleteKey.addAction(
            UIAction { [weak self] _ in self?.stopDeleting() },
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit],
        )
    }

    private func setupConstraints() {
        for (view, parent) in [
            (topRow, self), (stage, self), (keyStack, self),
            (cancelButton, topRow), (actionStack, topRow),
            (ring, stage), (circle, stage), (caption, stage),
            (symbol, circle), (spinner, circle),
        ] as [(UIView, UIView)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
        }
        // The system decides the height for a moment while the keyboard appears.
        totalHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            totalHeight, topRowHeight, bottomRowHeight, circleSize, captionOffset,

            topRow.topAnchor.constraint(equalTo: topAnchor),
            topRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            topRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            stage.topAnchor.constraint(equalTo: topRow.bottomAnchor),
            stage.leadingAnchor.constraint(equalTo: leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor),
            stage.bottomAnchor.constraint(equalTo: keyStack.topAnchor),
            keyStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            keyStack.bottomAnchor.constraint(equalTo: bottomAnchor),

            cancelButton.topAnchor.constraint(equalTo: topRow.topAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: topRow.bottomAnchor),
            cancelButton.leadingAnchor.constraint(equalTo: topRow.leadingAnchor, constant: 12),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 68),
            cancelButton.trailingAnchor.constraint(lessThanOrEqualTo: topRow.trailingAnchor, constant: -12),
            actionStack.topAnchor.constraint(equalTo: topRow.topAnchor),
            actionStack.bottomAnchor.constraint(equalTo: topRow.bottomAnchor),
            actionStack.leadingAnchor.constraint(equalTo: topRow.leadingAnchor, constant: 12),
            actionStack.trailingAnchor.constraint(equalTo: topRow.trailingAnchor, constant: -12),

            circle.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            circle.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            circle.heightAnchor.constraint(equalTo: circle.widthAnchor),
            ring.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            ring.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            ring.widthAnchor.constraint(equalTo: circle.widthAnchor),
            ring.heightAnchor.constraint(equalTo: circle.heightAnchor),
            symbol.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            caption.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 16),
            caption.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -16),

            nextKeyboardKey.widthAnchor.constraint(equalToConstant: 44),
            deleteKey.widthAnchor.constraint(equalToConstant: 44),
            returnKey.widthAnchor.constraint(equalToConstant: 87),
        ])
    }

    private static func font(size: CGFloat) -> UIFont {
        UIFontMetrics.default.scaledFont(for: .monospacedDigitSystemFont(ofSize: size, weight: .regular), maximumPointSize: size + 2)
    }

    // MARK: - Touches

    @objc private func handlePress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            pressStartedAt = .now
            scaleCircle(0.93)
            callbacks.onPress()
        case .ended, .cancelled, .failed:
            guard let pressStartedAt else { return }
            self.pressStartedAt = nil
            scaleCircle(1)
            if gesture.state == .ended {
                callbacks.onRelease(Date.now.timeIntervalSince(pressStartedAt) >= Self.holdDuration)
            }
        default:
            break
        }
    }

    private func scaleCircle(_ scale: CGFloat) {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.circle.transform = CGAffineTransform(scaleX: scale, y: scale)
        }
    }

    /// Deletes once, then again and again while the key stays pressed.
    private func startDeleting() {
        stopDeleting()
        callbacks.onDelete()
        repeatDeleting(after: 0.4)
    }

    private func repeatDeleting(after delay: TimeInterval) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.deleteTimer != nil, self.window != nil else { return }
                self.callbacks.onDelete()
                self.repeatDeleting(after: 0.08)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        deleteTimer = timer
    }

    private func stopDeleting() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }
}
