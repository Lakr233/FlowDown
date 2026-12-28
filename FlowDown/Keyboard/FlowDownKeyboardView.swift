import UIKit

/// Strict height metrics locking the FlowDown Voice Keyboard to `272 pt` in portrait (`44 + 176 + 52`)
/// and `216 pt` in compact/landscape (`40 + 128 + 48`) with `0 pt` variance across every state.
struct KeyboardLayoutMetrics: Equatable, Sendable {
    static let portraitTotalHeight: CGFloat = 272
    static let portraitTopBarHeight: CGFloat = 44
    static let portraitCenterStageHeight: CGFloat = 176
    static let portraitBottomRowHeight: CGFloat = 52

    static let compactTotalHeight: CGFloat = 216
    static let compactTopBarHeight: CGFloat = 40
    static let compactCenterStageHeight: CGFloat = 128
    static let compactBottomRowHeight: CGFloat = 48

    let isCompactHeight: Bool

    var totalHeight: CGFloat { isCompactHeight ? Self.compactTotalHeight : Self.portraitTotalHeight }
    var topBarHeight: CGFloat { isCompactHeight ? Self.compactTopBarHeight : Self.portraitTopBarHeight }
    var centerStageHeight: CGFloat { isCompactHeight ? Self.compactCenterStageHeight : Self.portraitCenterStageHeight }
    var bottomRowHeight: CGFloat { isCompactHeight ? Self.compactBottomRowHeight : Self.portraitBottomRowHeight }
    var livePreviewHeight: CGFloat { isCompactHeight ? 50 : 58 }
    var micButtonSize: CGFloat { isCompactHeight ? 62 : 78 }
    var recCancelSize: CGFloat { isCompactHeight ? 42 : 46 }
    var recDoneSize: CGFloat { isCompactHeight ? 48 : 54 }
    var polishDraftMaxHeight: CGFloat { isCompactHeight ? 48 : 58 }
    var polishPillHeight: CGFloat { isCompactHeight ? 36 : 38 }
    var noticeCTAHeight: CGFloat { isCompactHeight ? 30 : 34 }
    var drawerHeaderHeight: CGFloat { isCompactHeight ? 34 : 38 }
    var disclosureButtonHeight: CGFloat { isCompactHeight ? 32 : 36 }
}

/// Color palette matching the approved FlowDown v2 Voice Keyboard design in light and dark appearance.
enum KeyboardPalette {
    static let accent = UIColor(red: 0x41 / 255.0, green: 0xBE / 255.0, blue: 0xAB / 255.0, alpha: 1)

    static let accentInk = dynamic(
        light: UIColor(red: 0x1F / 255.0, green: 0x8A / 255.0, blue: 0x7B / 255.0, alpha: 1),
        dark: UIColor(red: 0x5E / 255.0, green: 0xD3 / 255.0, blue: 0xBF / 255.0, alpha: 1),
    )

    static let accentSoft = dynamic(
        light: UIColor(red: 0x41 / 255.0, green: 0xBE / 255.0, blue: 0xAB / 255.0, alpha: 0.14),
        dark: UIColor(red: 0x41 / 255.0, green: 0xBE / 255.0, blue: 0xAB / 255.0, alpha: 0.20),
    )

    static let background = dynamic(
        light: UIColor(red: 0xE5 / 255.0, green: 0xE7 / 255.0, blue: 0xED / 255.0, alpha: 1),
        dark: UIColor(red: 0x1B / 255.0, green: 0x1B / 255.0, blue: 0x1E / 255.0, alpha: 1),
    )

    static let surface = dynamic(
        light: UIColor(white: 1.0, alpha: 0.94),
        dark: UIColor(red: 0x2C / 255.0, green: 0x2C / 255.0, blue: 0x2E / 255.0, alpha: 0.92),
    )

    static let keyFill = dynamic(
        light: .white,
        dark: UIColor(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3D / 255.0, alpha: 1),
    )

    static let altKeyFill = dynamic(
        light: UIColor(red: 0xC9 / 255.0, green: 0xCD / 255.0, blue: 0xD7 / 255.0, alpha: 1),
        dark: UIColor(red: 0x2A / 255.0, green: 0x2A / 255.0, blue: 0x2D / 255.0, alpha: 1),
    )

    static let keyShadow = dynamic(
        light: UIColor(white: 0, alpha: 0.22),
        dark: UIColor(white: 0, alpha: 0.48),
    )

    static let pillFill = dynamic(
        light: UIColor(white: 1.0, alpha: 0.86),
        dark: UIColor(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3D / 255.0, alpha: 0.90),
    )

    static let border = dynamic(
        light: UIColor(red: 60 / 255.0, green: 60 / 255.0, blue: 67 / 255.0, alpha: 0.12),
        dark: UIColor(white: 1.0, alpha: 0.10),
    )

    static let sheetBackground = dynamic(
        light: UIColor(red: 0xF6 / 255.0, green: 0xF7 / 255.0, blue: 0xFA / 255.0, alpha: 1.0),
        dark: UIColor(red: 0x22 / 255.0, green: 0x22 / 255.0, blue: 0x25 / 255.0, alpha: 1.0),
    )

    static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
}

/// Real-time 14-bar voice waveform visualizer rendered inside the fixed `recording` stage.
final class KeyboardWaveformView: UIView {
    private static let barCount = 14
    private static let phaseOffsets: [CGFloat] = [
        0.35, 0.60, 0.85, 0.50, 0.95, 0.72, 1.0,
        0.92, 0.68, 0.88, 0.54, 0.78, 0.58, 0.38,
    ]

    private var barLayers: [CALayer] = []
    private var levels: [CGFloat] = Array(repeating: 0.22, count: barCount)
    private var phaseTick: Int = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for _ in 0 ..< Self.barCount {
            let bar = CALayer()
            bar.backgroundColor = KeyboardPalette.accent.cgColor
            bar.cornerRadius = 1.75
            layer.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func update(level: Float) {
        phaseTick &+= 1
        let clamped = CGFloat(min(1, max(0.08, level)))
        for idx in 0 ..< Self.barCount {
            let wave = 0.5 + 0.5 * sin(CGFloat(phaseTick) * 0.55 + CGFloat(idx) * 0.68)
            let envelope = Self.phaseOffsets[idx]
            let target = min(1.0, max(0.18, clamped * (0.45 + 0.55 * wave) * envelope + 0.14 * wave))
            levels[idx] = levels[idx] * 0.45 + target * 0.55
        }
        setNeedsLayout()
    }

    func reset() {
        levels = Self.phaseOffsets.map { 0.22 + 0.14 * $0 }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barWidth: CGFloat = 3.5
        let spacing: CGFloat = 4.0
        let totalWidth = CGFloat(Self.barCount) * barWidth + CGFloat(Self.barCount - 1) * spacing
        let startX = max(0, (bounds.width - totalWidth) / 2)
        let maxHeight = max(12, min(36, bounds.height - 4))
        let minHeight: CGFloat = 7

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in barLayers.enumerated() {
            let h = minHeight + (maxHeight - minHeight) * levels[index]
            let x = startX + CGFloat(index) * (barWidth + spacing)
            let y = (bounds.height - h) / 2
            bar.frame = CGRect(x: x, y: y, width: barWidth, height: h)
            bar.backgroundColor = KeyboardPalette.accent.withAlphaComponent(index.isMultiple(of: 2) ? 1.0 : 0.85).cgColor
        }
        CATransaction.commit()
    }
}

/// Complete FlowDown Voice Keyboard root view with a single immutable-priority `heightAnchor` constraint
/// guaranteeing `0 pt` height jitter across all 7 states, inline subscription drawer, and Dynamic Type sizes.
@MainActor
final class FlowDownKeyboardView: UIView {
    struct Callbacks {
        var onOpenSwitcher: () -> Void = {}
        var onCloseSwitcher: () -> Void = {}
        var onSelectSubscription: (KeyboardSubscriptionOption) -> Void = { _ in }
        var onConfirmCloudDisclosure: () -> Void = {}
        var onCancelCloudDisclosure: () -> Void = {}
        var onOpenSettings: () -> Void = {}
        var onMicTap: () -> Void = {}
        var onMicHoldStart: () -> Void = {}
        var onMicHoldRelease: () -> Void = {}
        var onCancelRecording: () -> Void = {}
        var onFinishRecording: () -> Void = {}
        var onUseRawNow: () -> Void = {}
        var onToggleRevert: () -> Void = {}
        var onOpenNoAccessSettings: () -> Void = {}
        var onOpenFallbackInApp: () -> Void = {}
        var onApplyRecovery: () -> Void = {}
        var onDismissRecovery: () -> Void = {}
        var onInsertText: (String) -> Void = { _ in }
        var onBackspace: () -> Void = {}
        var onReturn: () -> Void = {}
        var onNextKeyboard: () -> Void = {}
    }

    var callbacks = Callbacks()

    private(set) var metrics: KeyboardLayoutMetrics
    private(set) var rootHeightConstraint: NSLayoutConstraint!
    private var topBarHeightConstraint: NSLayoutConstraint!
    private var topNormalRowTopConstraint: NSLayoutConstraint!
    private var subscriptionToSettingsTrailing: NSLayoutConstraint!
    private var subscriptionToTimerTrailing: NSLayoutConstraint!
    private var subscriptionToActionTrailing: NSLayoutConstraint!
    private var bottomRowHeightConstraint: NSLayoutConstraint!
    private var livePreviewHeightConstraint: NSLayoutConstraint!
    private var micWidthConstraint: NSLayoutConstraint!
    private var micHeightConstraint: NSLayoutConstraint!
    private var micHaloWidthConstraint: NSLayoutConstraint!
    private var micHaloHeightConstraint: NSLayoutConstraint!
    private var micCaptionTopConstraint: NSLayoutConstraint!
    private var recordingBottomConstraint: NSLayoutConstraint!
    private var recCancelBottomConstraint: NSLayoutConstraint!
    private var recCancelWidthConstraint: NSLayoutConstraint!
    private var recCancelHeightConstraint: NSLayoutConstraint!
    private var recDoneWidthConstraint: NSLayoutConstraint!
    private var recDoneHeightConstraint: NSLayoutConstraint!
    private var polishingTopConstraint: NSLayoutConstraint!
    private var polishingBottomConstraint: NSLayoutConstraint!
    private var polishDraftTopConstraint: NSLayoutConstraint!
    private var polishDraftMaxHeightConstraint: NSLayoutConstraint!
    private var polishDraftLabelTopConstraint: NSLayoutConstraint!
    private var polishDraftLabelBottomConstraint: NSLayoutConstraint!
    private var polishPillTopConstraint: NSLayoutConstraint!
    private var polishPillHeightConstraint: NSLayoutConstraint!
    private var noticeTitleTopConstraint: NSLayoutConstraint!
    private var noticeDescTopConstraint: NSLayoutConstraint!
    private var noticeCTATopConstraint: NSLayoutConstraint!
    private var noticeCTAHeightConstraint: NSLayoutConstraint!
    private var noticeCTABottomConstraint: NSLayoutConstraint!
    private var drawerHeaderHeightConstraint: NSLayoutConstraint!
    private var disclosureTitleTopConstraint: NSLayoutConstraint!
    private var disclosureBodyTopConstraint: NSLayoutConstraint!
    private var disclosureButtonsTopConstraint: NSLayoutConstraint!
    private var disclosureButtonsHeightConstraint: NSLayoutConstraint!
    private var disclosureButtonsBottomConstraint: NSLayoutConstraint!

    private var currentSnapshot = KeyboardViewSnapshot()
    private var micPressStartedAt: Date?
    private var didStartHoldRecording = false
    private var isBackspacePressed = false
    private var backspacePressToken: UInt64 = 0
    private var backspaceDelayTimer: Timer?
    private var backspaceRepeatTimer: Timer?
    private var drawerOptionButtons: [UIButton] = []
    private var lastRenderedDrawerOptions: [KeyboardSubscriptionOption] = []
    private var lastRenderedDrawerSelectedID: String?
    private var lastRenderedDrawerOpen = false
    private var lastRenderedPendingDisclosureID: String?
    private(set) var testDrawerRebuildCount: Int = 0

    // Structural sections
    private let topBorderView = UIView()
    private let topBarContainer = UIView()
    private let centerStageContainer = UIView()
    private let bottomRowContainer = UIView()

    // Top bar normal controls
    private let topNormalRow = UIView()
    private let subscriptionPill = UIButton(type: .custom)
    private let subscriptionPillStack = UIStackView()
    private let subscriptionDot = UIView()
    private let subscriptionTitleLabel = UILabel()
    private let subscriptionChevron = UIImageView()

    private let settingsButton = UIButton(type: .system)
    private let timerPill = UIView()
    private let timerLiveDot = UIView()
    private let timerValueLabel = UILabel()
    private let topActionPill = UIButton(type: .custom)

    // Top bar recovery banner
    private let recoveryBanner = UIView()
    private let recoveryBannerLabel = UILabel()
    private let recoveryApplyButton = UIButton(type: .system)
    private let recoveryDismissButton = UIButton(type: .system)

    // Center stage views (all pinned strictly inside centerStageContainer)
    private let readyContainer = UIView()
    private let micHaloView = UIView()
    private let micButton = UIButton(type: .custom)
    private let micCaptionLabel = UILabel()

    private let recordingContainer = UIView()
    private let livePreviewCard = UIView()
    private let livePreviewTextView = UITextView()
    private let recCancelButton = UIButton(type: .system)
    private let waveformView = KeyboardWaveformView()
    private let recDoneButton = UIButton(type: .system)

    private let polishingContainer = UIView()
    private let polishDraftCard = UIView()
    private let polishDraftLabel = UILabel()
    private let polishPill = UIView()
    private let polishSpinner = UIActivityIndicatorView(style: .medium)
    private let polishStatusLabel = UILabel()

    private let noticeCard = UIView()
    private let noticeTitleLabel = UILabel()
    private let noticeDescLabel = UILabel()
    private let noticeCTAButton = UIButton(type: .system)

    // Bottom utility editing row
    private let bottomStack = UIStackView()
    private let globeButton = UIButton(type: .system)
    private let commaButton = UIButton(type: .system)
    private let periodButton = UIButton(type: .system)
    private let spaceButton = UIButton(type: .system)
    private let backspaceButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)

    // Inline subscription picker overlay (strictly inside root 272 pt / 216 pt bounds)
    private let drawerOverlay = UIView()
    private let drawerHeader = UIView()
    private let drawerTitleLabel = UILabel()
    private let drawerCloseButton = UIButton(type: .system)
    private let drawerSeparator = UIView()
    private let drawerScrollView = UIScrollView()
    private let drawerListStack = UIStackView()

    // Inline Guideline 5.1.2(i) first-cloud disclosure inside the same opaque drawer bounds
    private let drawerDisclosureContainer = UIView()
    private let drawerDisclosureCard = UIView()
    private let drawerDisclosureTitleLabel = UILabel()
    private let drawerDisclosureBodyLabel = UILabel()
    private let drawerDisclosureButtonsStack = UIStackView()
    private let drawerDisclosureCancelButton = UIButton(type: .system)
    private let drawerDisclosureContinueButton = UIButton(type: .system)

    // Exposed test hooks (read-only accessors for deterministic UI/layout verification)
    var testCommaButton: UIButton { commaButton }
    var testPeriodButton: UIButton { periodButton }
    var testSpaceButton: UIButton { spaceButton }
    var testBackspaceButton: UIButton { backspaceButton }
    var testReturnButton: UIButton { returnButton }
    var testGlobeButton: UIButton { globeButton }
    var testSubscriptionPill: UIButton { subscriptionPill }
    var testSubscriptionTitleLabel: UILabel { subscriptionTitleLabel }
    var testSubscriptionChevron: UIImageView { subscriptionChevron }
    var testSettingsButton: UIButton { settingsButton }
    var testTimerPill: UIView { timerPill }
    var testDrawerOverlay: UIView { drawerOverlay }
    var testDrawerConsentContainer: UIView { drawerDisclosureContainer }
    var testDrawerConsentCancelButton: UIButton { drawerDisclosureCancelButton }
    var testDrawerConsentContinueButton: UIButton { drawerDisclosureContinueButton }
    var testLivePreviewTextView: UITextView { livePreviewTextView }
    var testTopActionPill: UIButton { topActionPill }
    var testNoticeCTAButton: UIButton { noticeCTAButton }
    var testRecoveryApplyButton: UIButton { recoveryApplyButton }

    init(isCompactHeight: Bool = false) {
        metrics = KeyboardLayoutMetrics(isCompactHeight: isCompactHeight)
        super.init(frame: CGRect(x: 0, y: 0, width: 393, height: metrics.totalHeight))
        setupHierarchy()
        setupConstraints()
        applyCompactMetrics()
        applyPalette()
        apply(snapshot: currentSnapshot)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    deinit {
        backspaceDelayTimer?.invalidate()
        backspaceRepeatTimer?.invalidate()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopBackspaceTimers()
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: metrics.totalHeight)
    }

    func updateCompactHeight(_ isCompact: Bool) {
        let updated = KeyboardLayoutMetrics(isCompactHeight: isCompact)
        guard updated != metrics else { return }
        metrics = updated
        applyCompactMetrics()
        invalidateIntrinsicContentSize()
    }

    private func applyCompactMetrics() {
        let compact = metrics.isCompactHeight
        rootHeightConstraint.constant = metrics.totalHeight
        topBarHeightConstraint.constant = metrics.topBarHeight
        topNormalRowTopConstraint.constant = compact ? 4 : 6
        bottomRowHeightConstraint.constant = metrics.bottomRowHeight
        livePreviewHeightConstraint.constant = metrics.livePreviewHeight
        livePreviewTextView.textContainerInset = UIEdgeInsets(
            top: compact ? 5 : 7,
            left: 8,
            bottom: compact ? 5 : 7,
            right: 8,
        )
        micWidthConstraint.constant = metrics.micButtonSize
        micHeightConstraint.constant = metrics.micButtonSize
        micHaloWidthConstraint.constant = metrics.micButtonSize + 16
        micHaloHeightConstraint.constant = metrics.micButtonSize + 16
        micButton.layer.cornerRadius = metrics.micButtonSize / 2
        micHaloView.layer.cornerRadius = (metrics.micButtonSize + 16) / 2
        micCaptionTopConstraint.constant = compact ? 8 : 12

        recordingBottomConstraint.constant = compact ? -4 : -8
        recCancelBottomConstraint.constant = compact ? -4 : -6
        recCancelWidthConstraint.constant = metrics.recCancelSize
        recCancelHeightConstraint.constant = metrics.recCancelSize
        recCancelButton.layer.cornerRadius = metrics.recCancelSize / 2
        recDoneWidthConstraint.constant = metrics.recDoneSize
        recDoneHeightConstraint.constant = metrics.recDoneSize
        recDoneButton.layer.cornerRadius = metrics.recDoneSize / 2

        polishingTopConstraint.constant = compact ? 4 : 6
        polishingBottomConstraint.constant = compact ? -4 : -8
        polishDraftTopConstraint.constant = compact ? 2 : 6
        polishDraftMaxHeightConstraint.constant = metrics.polishDraftMaxHeight
        polishDraftLabelTopConstraint.constant = compact ? 6 : 8
        polishDraftLabelBottomConstraint.constant = compact ? -6 : -8
        polishPillTopConstraint.constant = compact ? 10 : 14
        polishPillHeightConstraint.constant = metrics.polishPillHeight
        polishPill.layer.cornerRadius = metrics.polishPillHeight / 2

        noticeTitleTopConstraint.constant = compact ? 8 : 12
        noticeDescTopConstraint.constant = compact ? 3 : 5
        noticeCTATopConstraint.constant = compact ? 6 : 9
        noticeCTAHeightConstraint.constant = metrics.noticeCTAHeight
        noticeCTAButton.layer.cornerRadius = metrics.noticeCTAHeight / 2
        noticeCTABottomConstraint.constant = compact ? -8 : -12

        drawerHeaderHeightConstraint.constant = metrics.drawerHeaderHeight
        disclosureTitleTopConstraint.constant = compact ? 10 : 14
        disclosureBodyTopConstraint.constant = compact ? 4 : 6
        disclosureButtonsTopConstraint.constant = compact ? 10 : 14
        disclosureButtonsHeightConstraint.constant = metrics.disclosureButtonHeight
        disclosureButtonsBottomConstraint.constant = compact ? -10 : -14
        drawerDisclosureCancelButton.layer.cornerRadius = metrics.disclosureButtonHeight / 2
        drawerDisclosureContinueButton.layer.cornerRadius = metrics.disclosureButtonHeight / 2
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            applyPalette()
        }
        if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass {
            updateCompactHeight(traitCollection.verticalSizeClass == .compact)
        }
    }

    // MARK: - Apply Snapshot

    func apply(snapshot: KeyboardViewSnapshot) {
        currentSnapshot = snapshot

        // Top bar mode
        let isRecover = snapshot.visualState == .recover
        topNormalRow.isHidden = isRecover
        recoveryBanner.isHidden = !isRecover

        // Subscription pill label & dot
        if let notice = snapshot.statusNotice, !notice.isEmpty, snapshot.visualState == .ready {
            subscriptionTitleLabel.text = notice
            subscriptionDot.backgroundColor = .systemOrange
        } else if snapshot.visualState == .done, let insertion = snapshot.lastInsertion {
            if insertion.isShowingRaw {
                subscriptionTitleLabel.text = String(localized: "Reverted to original text")
                subscriptionDot.backgroundColor = .secondaryLabel
            } else {
                subscriptionTitleLabel.text = String(
                    format: String(localized: "Polished with %@"),
                    insertion.subscriptionName,
                )
                subscriptionDot.backgroundColor = KeyboardPalette.accent
            }
        } else {
            subscriptionTitleLabel.text = snapshot.selectedOption.displayName
            subscriptionDot.backgroundColor = snapshot.selectedOption.isSystemOnly
                ? .secondaryLabel
                : KeyboardPalette.accent
        }

        // Top right control
        settingsButton.isHidden = true
        timerPill.isHidden = true
        topActionPill.isHidden = true

        switch snapshot.visualState {
        case .recording:
            timerPill.isHidden = false
            timerValueLabel.text = KeyboardStateMachine.formattedDuration(seconds: snapshot.recordingSeconds)
        case .polishing:
            topActionPill.isHidden = false
            let title = snapshot.rawDraftText.isEmpty
                ? String(localized: "Cancel")
                : String(localized: "Use Original")
            configureTopActionPill(title: title, isNeutral: true)
        case .done:
            if let insertion = snapshot.lastInsertion {
                topActionPill.isHidden = false
                let title = insertion.isShowingRaw
                    ? String(localized: "Restore Polished")
                    : String(localized: "Revert")
                configureTopActionPill(title: title, isNeutral: false)
            } else {
                settingsButton.isHidden = false
            }
        case .ready, .noaccess, .fallback:
            settingsButton.isHidden = false
        case .recover:
            recoveryBannerLabel.text = snapshot.recoveryDraft?.source == .mainAppFallback
                ? String(localized: "Voice recording ready from FlowDown")
                : String(localized: "Interrupted recording found")
        }

        // Constrain subscription pill trailing edge to whichever right-side control is visible (-8 pt)
        subscriptionToSettingsTrailing.isActive = !settingsButton.isHidden
        subscriptionToTimerTrailing.isActive = !timerPill.isHidden
        subscriptionToActionTrailing.isActive = !topActionPill.isHidden

        // Disable subscription switcher pill & hide chevron in .noaccess and non-interactive states
        let keysInteractive = snapshot.areBottomKeysInteractive
        let canOpenSwitcher = keysInteractive && snapshot.visualState != .noaccess
        subscriptionPill.isUserInteractionEnabled = canOpenSwitcher
        subscriptionChevron.isHidden = !canOpenSwitcher

        // Center stage visibility (strictly one active card at a time)
        let showReady = snapshot.visualState == .ready || snapshot.visualState == .done || snapshot.visualState == .recover
        readyContainer.isHidden = !showReady
        recordingContainer.isHidden = snapshot.visualState != .recording
        polishingContainer.isHidden = snapshot.visualState != .polishing
        noticeCard.isHidden = !(snapshot.visualState == .noaccess || snapshot.visualState == .fallback)

        // Single progress indicator guarantee (max 1 per screen)
        if snapshot.visualState == .polishing {
            if !polishSpinner.isAnimating { polishSpinner.startAnimating() }
        } else {
            if polishSpinner.isAnimating { polishSpinner.stopAnimating() }
        }

        // Ready caption
        micCaptionLabel.text = snapshot.selectedOption.isSystemOnly
            ? String(localized: "Tap or hold to speak, on-device offline")
            : String(localized: "Tap or hold to speak")

        // Recording live preview (strictly fixed 2-line box scrolling to tail)
        if snapshot.visualState == .recording {
            updateLivePreviewText(stable: snapshot.stableTranscript, volatile: snapshot.volatileTranscript)
            waveformView.update(level: snapshot.audioLevel)
        } else {
            waveformView.reset()
        }

        // Polishing draft & label
        if snapshot.visualState == .polishing {
            let draft = snapshot.rawDraftText
            polishDraftLabel.text = draft.isEmpty ? String(localized: "Processing speech...") : draft
            let name = snapshot.selectedOption.displayName
            if snapshot.selectedOption.processingMode == .nativeAudio {
                polishStatusLabel.text = String(format: String(localized: "Transcribing and polishing with %@..."), name)
            } else {
                polishStatusLabel.text = String(format: String(localized: "Polishing with %@..."), name)
            }
        }

        // Notice cards (noaccess / fallback)
        if snapshot.visualState == .noaccess {
            noticeTitleLabel.text = String(localized: "Allow Full Access Required")
            noticeDescLabel.text = String(localized: "Enable Full Access in Settings > General > Keyboard > Keyboards > FlowDown > Allow Full Access to record in the keyboard and polish with your chosen subscription. Basic keys below work now.")
            noticeCTAButton.setTitle(String(localized: "Open Settings"), for: .normal)
        } else if snapshot.visualState == .fallback {
            noticeTitleLabel.text = String(localized: "Keyboard Recording Unavailable")
            noticeDescLabel.text = fallbackDescription(for: snapshot.fallbackReason)
            noticeCTAButton.setTitle(String(localized: "Record in FlowDown"), for: .normal)
        }

        // Bottom editing row (always active in ready, done, noaccess, fallback, recover)
        bottomRowContainer.alpha = keysInteractive ? 1.0 : 0.42
        bottomRowContainer.isUserInteractionEnabled = keysInteractive
        globeButton.isHidden = !snapshot.needsInputModeSwitchKey

        let returnTitle = KeyboardStateMachine.localizedReturnKeyTitle(for: snapshot.returnKeyType)
        returnButton.setTitle(returnTitle, for: .normal)
        if snapshot.hasDocumentText {
            returnButton.backgroundColor = KeyboardPalette.accent
            returnButton.setTitleColor(.white, for: .normal)
        } else {
            returnButton.backgroundColor = KeyboardPalette.altKeyFill
            returnButton.setTitleColor(.label, for: .normal)
        }

        // Inline 100% opaque subscription drawer (strictly within 272 pt / 216 pt bounds)
        let shouldShowDrawer = snapshot.isSubscriptionDrawerOpen && canOpenSwitcher
        if !keysInteractive || shouldShowDrawer {
            stopBackspaceTimers()
        }

        if shouldShowDrawer {
            if lastRenderedDrawerOptions != snapshot.availableOptions
                || lastRenderedDrawerSelectedID != snapshot.selectedOption.id
                || drawerOptionButtons.isEmpty
            {
                rebuildDrawerOptions(options: snapshot.availableOptions, selected: snapshot.selectedOption)
                lastRenderedDrawerOptions = snapshot.availableOptions
                lastRenderedDrawerSelectedID = snapshot.selectedOption.id
            }
            let pendingAccount = snapshot.pendingCloudDisclosureAccount
            if lastRenderedPendingDisclosureID != pendingAccount?.accountID || !lastRenderedDrawerOpen {
                updateDrawerDisclosureState(pendingAccount: pendingAccount)
                lastRenderedPendingDisclosureID = pendingAccount?.accountID
            }
        }
        lastRenderedDrawerOpen = shouldShowDrawer

        // Hide underlying keyboard layers while drawer is open so zero ghost controls bleed through.
        topBarContainer.isHidden = shouldShowDrawer
        centerStageContainer.isHidden = shouldShowDrawer
        bottomRowContainer.isHidden = shouldShowDrawer
        drawerOverlay.isHidden = !shouldShowDrawer
        drawerOverlay.alpha = shouldShowDrawer ? 1 : 0
        drawerOverlay.isUserInteractionEnabled = shouldShowDrawer
    }

    // MARK: - Setup Hierarchy

    private func setupHierarchy() {
        clipsToBounds = true
        backgroundColor = KeyboardPalette.background

        topBorderView.translatesAutoresizingMaskIntoConstraints = false
        topBarContainer.translatesAutoresizingMaskIntoConstraints = false
        centerStageContainer.translatesAutoresizingMaskIntoConstraints = false
        bottomRowContainer.translatesAutoresizingMaskIntoConstraints = false
        drawerOverlay.translatesAutoresizingMaskIntoConstraints = false

        [topBorderView, topBarContainer, centerStageContainer, bottomRowContainer, drawerOverlay].forEach(addSubview)

        setupTopBar()
        setupReadyStage()
        setupRecordingStage()
        setupPolishingStage()
        setupNoticeCard()
        setupBottomRow()
        setupSubscriptionDrawer()
    }

    private func setupTopBar() {
        topNormalRow.translatesAutoresizingMaskIntoConstraints = false
        recoveryBanner.translatesAutoresizingMaskIntoConstraints = false
        topBarContainer.addSubview(topNormalRow)
        topBarContainer.addSubview(recoveryBanner)

        // Left subscription pill
        subscriptionPill.translatesAutoresizingMaskIntoConstraints = false
        subscriptionPill.layer.cornerRadius = 16
        subscriptionPill.layer.borderWidth = 0.5
        subscriptionPill.setContentHuggingPriority(UILayoutPriority(240), for: .horizontal)
        subscriptionPill.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        subscriptionPill.addTarget(self, action: #selector(handleSubscriptionPillTap), for: .touchUpInside)
        subscriptionPill.accessibilityLabel = String(localized: "Switch Voice Subscription")

        subscriptionPillStack.translatesAutoresizingMaskIntoConstraints = false
        subscriptionPillStack.axis = .horizontal
        subscriptionPillStack.alignment = .center
        subscriptionPillStack.spacing = 5
        subscriptionPillStack.isUserInteractionEnabled = false

        subscriptionDot.translatesAutoresizingMaskIntoConstraints = false
        subscriptionDot.layer.cornerRadius = 3.5
        subscriptionDot.isUserInteractionEnabled = false

        subscriptionTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subscriptionTitleLabel.font = clampedFont(size: 13, weight: .semibold)
        subscriptionTitleLabel.textColor = .label
        subscriptionTitleLabel.lineBreakMode = .byTruncatingTail
        subscriptionTitleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        subscriptionTitleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        subscriptionTitleLabel.isUserInteractionEnabled = false

        subscriptionChevron.translatesAutoresizingMaskIntoConstraints = false
        subscriptionChevron.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        subscriptionChevron.tintColor = .secondaryLabel
        subscriptionChevron.contentMode = .scaleAspectFit
        subscriptionChevron.isUserInteractionEnabled = false

        [subscriptionDot, subscriptionTitleLabel, subscriptionChevron].forEach(subscriptionPillStack.addArrangedSubview)
        subscriptionPillStack.setCustomSpacing(6, after: subscriptionDot)
        subscriptionPill.addSubview(subscriptionPillStack)

        // Right controls
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.layer.cornerRadius = 16
        settingsButton.layer.borderWidth = 0.5
        settingsButton.tintColor = .secondaryLabel
        settingsButton.setImage(UIImage(systemName: "gearshape", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)), for: .normal)
        settingsButton.accessibilityLabel = String(localized: "Keyboard Settings")
        settingsButton.addTarget(self, action: #selector(handleSettingsTap), for: .touchUpInside)

        timerPill.translatesAutoresizingMaskIntoConstraints = false
        timerPill.layer.cornerRadius = 15
        timerPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        timerPill.setContentHuggingPriority(.required, for: .horizontal)
        timerLiveDot.translatesAutoresizingMaskIntoConstraints = false
        timerLiveDot.layer.cornerRadius = 3.5
        timerLiveDot.backgroundColor = KeyboardPalette.accent
        timerValueLabel.translatesAutoresizingMaskIntoConstraints = false
        timerValueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timerValueLabel.textColor = KeyboardPalette.accentInk
        timerValueLabel.text = "0:00"
        timerValueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timerValueLabel.setContentHuggingPriority(.required, for: .horizontal)
        timerPill.addSubview(timerLiveDot)
        timerPill.addSubview(timerValueLabel)

        topActionPill.translatesAutoresizingMaskIntoConstraints = false
        topActionPill.layer.cornerRadius = 15
        topActionPill.titleLabel?.font = clampedFont(size: 13, weight: .semibold)
        topActionPill.contentEdgeInsets = UIEdgeInsets(top: 0, left: 11, bottom: 0, right: 11)
        topActionPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        topActionPill.setContentHuggingPriority(.required, for: .horizontal)
        topActionPill.addTarget(self, action: #selector(handleTopActionTap), for: .touchUpInside)

        [subscriptionPill, settingsButton, timerPill, topActionPill].forEach(topNormalRow.addSubview)

        // Recovery banner
        recoveryBanner.layer.cornerRadius = 16
        recoveryBanner.layer.borderWidth = 0.5
        recoveryBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        recoveryBannerLabel.font = clampedFont(size: 12.5, weight: .medium)
        recoveryBannerLabel.textColor = .label
        recoveryBannerLabel.lineBreakMode = .byTruncatingTail
        recoveryBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        recoveryApplyButton.translatesAutoresizingMaskIntoConstraints = false
        recoveryApplyButton.setTitle(String(localized: "Insert"), for: .normal)
        recoveryApplyButton.setTitleColor(.white, for: .normal)
        recoveryApplyButton.backgroundColor = KeyboardPalette.accent
        recoveryApplyButton.titleLabel?.font = clampedFont(size: 12, weight: .semibold)
        recoveryApplyButton.layer.cornerRadius = 12
        recoveryApplyButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        recoveryApplyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        recoveryApplyButton.setContentHuggingPriority(.required, for: .horizontal)
        recoveryApplyButton.addTarget(self, action: #selector(handleRecoveryApply), for: .touchUpInside)

        recoveryDismissButton.translatesAutoresizingMaskIntoConstraints = false
        recoveryDismissButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)), for: .normal)
        recoveryDismissButton.tintColor = .secondaryLabel
        recoveryDismissButton.accessibilityLabel = String(localized: "Discard")
        recoveryDismissButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        recoveryDismissButton.setContentHuggingPriority(.required, for: .horizontal)
        recoveryDismissButton.addTarget(self, action: #selector(handleRecoveryDismiss), for: .touchUpInside)

        [recoveryBannerLabel, recoveryApplyButton, recoveryDismissButton].forEach(recoveryBanner.addSubview)
    }

    private func setupReadyStage() {
        readyContainer.translatesAutoresizingMaskIntoConstraints = false
        centerStageContainer.addSubview(readyContainer)

        micHaloView.translatesAutoresizingMaskIntoConstraints = false
        micHaloView.backgroundColor = KeyboardPalette.accentSoft
        micHaloView.layer.cornerRadius = (metrics.micButtonSize + 16) / 2
        micHaloView.isUserInteractionEnabled = false

        micButton.translatesAutoresizingMaskIntoConstraints = false
        micButton.backgroundColor = KeyboardPalette.accent
        micButton.tintColor = .white
        micButton.layer.cornerRadius = metrics.micButtonSize / 2
        micButton.setImage(UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .medium)), for: .normal)
        micButton.accessibilityLabel = String(localized: "Start Voice Input")
        micButton.layer.shadowColor = KeyboardPalette.accent.cgColor
        micButton.layer.shadowOpacity = 0.28
        micButton.layer.shadowOffset = CGSize(width: 0, height: 6)
        micButton.layer.shadowRadius = 12
        micButton.addTarget(self, action: #selector(handleMicAccessibilityTap), for: .touchUpInside)

        let micPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleMicPressGesture(_:)))
        micPressGesture.minimumPressDuration = 0.0
        micPressGesture.cancelsTouchesInView = false
        micPressGesture.delegate = self
        centerStageContainer.addGestureRecognizer(micPressGesture)

        micCaptionLabel.translatesAutoresizingMaskIntoConstraints = false
        micCaptionLabel.font = clampedFont(size: 13, weight: .medium)
        micCaptionLabel.textColor = .secondaryLabel
        micCaptionLabel.textAlignment = .center
        micCaptionLabel.numberOfLines = 1
        micCaptionLabel.lineBreakMode = .byTruncatingTail

        [micHaloView, micButton, micCaptionLabel].forEach(readyContainer.addSubview)
    }

    private func setupRecordingStage() {
        recordingContainer.translatesAutoresizingMaskIntoConstraints = false
        centerStageContainer.addSubview(recordingContainer)

        livePreviewCard.translatesAutoresizingMaskIntoConstraints = false
        livePreviewCard.layer.cornerRadius = 14
        livePreviewCard.layer.borderWidth = 0.5
        livePreviewCard.clipsToBounds = true

        livePreviewTextView.translatesAutoresizingMaskIntoConstraints = false
        livePreviewTextView.backgroundColor = .clear
        livePreviewTextView.isEditable = false
        livePreviewTextView.isSelectable = false
        livePreviewTextView.showsVerticalScrollIndicator = false
        livePreviewTextView.showsHorizontalScrollIndicator = false
        livePreviewTextView.textContainerInset = UIEdgeInsets(top: 7, left: 8, bottom: 7, right: 8)
        livePreviewTextView.textContainer.lineFragmentPadding = 0
        livePreviewCard.addSubview(livePreviewTextView)

        recCancelButton.translatesAutoresizingMaskIntoConstraints = false
        recCancelButton.layer.cornerRadius = 23
        recCancelButton.layer.borderWidth = 0.5
        recCancelButton.tintColor = .label
        recCancelButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        recCancelButton.accessibilityLabel = String(localized: "Cancel")
        recCancelButton.addTarget(self, action: #selector(handleCancelRecording), for: .touchUpInside)

        waveformView.translatesAutoresizingMaskIntoConstraints = false

        recDoneButton.translatesAutoresizingMaskIntoConstraints = false
        recDoneButton.layer.cornerRadius = 27
        recDoneButton.backgroundColor = KeyboardPalette.accent
        recDoneButton.tintColor = .white
        recDoneButton.setImage(UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .bold)), for: .normal)
        recDoneButton.accessibilityLabel = String(localized: "Done")
        recDoneButton.addTarget(self, action: #selector(handleFinishRecording), for: .touchUpInside)

        [livePreviewCard, recCancelButton, waveformView, recDoneButton].forEach(recordingContainer.addSubview)
    }

    private func setupPolishingStage() {
        polishingContainer.translatesAutoresizingMaskIntoConstraints = false
        centerStageContainer.addSubview(polishingContainer)

        polishDraftCard.translatesAutoresizingMaskIntoConstraints = false
        polishDraftCard.layer.cornerRadius = 14
        polishDraftCard.layer.borderWidth = 0.5
        polishDraftCard.clipsToBounds = true

        polishDraftLabel.translatesAutoresizingMaskIntoConstraints = false
        polishDraftLabel.font = clampedFont(size: 14, weight: .regular)
        polishDraftLabel.textColor = .secondaryLabel
        polishDraftLabel.numberOfLines = 2
        polishDraftLabel.lineBreakMode = .byTruncatingTail
        polishDraftCard.addSubview(polishDraftLabel)

        polishPill.translatesAutoresizingMaskIntoConstraints = false
        polishPill.layer.cornerRadius = 19
        polishPill.layer.borderWidth = 0.5

        polishSpinner.translatesAutoresizingMaskIntoConstraints = false
        polishSpinner.color = KeyboardPalette.accent
        polishSpinner.hidesWhenStopped = true

        polishStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        polishStatusLabel.font = clampedFont(size: 14, weight: .medium)
        polishStatusLabel.textColor = .label
        polishStatusLabel.numberOfLines = 1
        polishStatusLabel.lineBreakMode = .byTruncatingTail

        polishPill.addSubview(polishSpinner)
        polishPill.addSubview(polishStatusLabel)
        polishingContainer.addSubview(polishDraftCard)
        polishingContainer.addSubview(polishPill)
    }

    private func setupNoticeCard() {
        noticeCard.translatesAutoresizingMaskIntoConstraints = false
        noticeCard.layer.cornerRadius = 16
        noticeCard.layer.borderWidth = 0.5
        centerStageContainer.addSubview(noticeCard)

        noticeTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeTitleLabel.font = clampedFont(size: 15, weight: .semibold)
        noticeTitleLabel.textColor = .label
        noticeTitleLabel.textAlignment = .center
        noticeTitleLabel.numberOfLines = 1
        noticeTitleLabel.lineBreakMode = .byTruncatingTail
        noticeTitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        noticeDescLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeDescLabel.font = clampedFont(size: 12.5, weight: .regular)
        noticeDescLabel.textColor = .secondaryLabel
        noticeDescLabel.textAlignment = .center
        noticeDescLabel.numberOfLines = 4
        noticeDescLabel.adjustsFontSizeToFitWidth = true
        noticeDescLabel.minimumScaleFactor = 0.78
        noticeDescLabel.lineBreakMode = .byTruncatingTail
        noticeDescLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        noticeCTAButton.translatesAutoresizingMaskIntoConstraints = false
        noticeCTAButton.backgroundColor = KeyboardPalette.accent
        noticeCTAButton.setTitleColor(.white, for: .normal)
        noticeCTAButton.titleLabel?.font = clampedFont(size: 14, weight: .semibold)
        noticeCTAButton.layer.cornerRadius = metrics.noticeCTAHeight / 2
        noticeCTAButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 18, bottom: 0, right: 18)
        noticeCTAButton.setContentCompressionResistancePriority(.required, for: .vertical)
        noticeCTAButton.addTarget(self, action: #selector(handleNoticeCTATap), for: .touchUpInside)

        [noticeTitleLabel, noticeDescLabel, noticeCTAButton].forEach(noticeCard.addSubview)
    }

    private func setupBottomRow() {
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.axis = .horizontal
        bottomStack.alignment = .fill
        bottomStack.distribution = .fill
        bottomStack.spacing = 6
        bottomRowContainer.addSubview(bottomStack)

        let punct = Self.localizedPunctuationPair()
        configureKeyButton(globeButton, isAlt: true)
        globeButton.setImage(UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        globeButton.accessibilityLabel = String(localized: "Next Keyboard")
        globeButton.addTarget(self, action: #selector(handleGlobeTap), for: .touchUpInside)

        configureKeyButton(commaButton, isAlt: false)
        commaButton.setTitle(punct.comma, for: .normal)
        commaButton.titleLabel?.font = clampedFont(size: 18, weight: .regular)
        commaButton.addTarget(self, action: #selector(handleCommaTap), for: .touchUpInside)

        configureKeyButton(periodButton, isAlt: false)
        periodButton.setTitle(punct.period, for: .normal)
        periodButton.titleLabel?.font = clampedFont(size: 18, weight: .regular)
        periodButton.addTarget(self, action: #selector(handlePeriodTap), for: .touchUpInside)

        configureKeyButton(spaceButton, isAlt: false)
        spaceButton.setTitle(String(localized: "Space"), for: .normal)
        spaceButton.titleLabel?.font = clampedFont(size: 14, weight: .regular)
        spaceButton.setTitleColor(.secondaryLabel, for: .normal)
        spaceButton.addTarget(self, action: #selector(handleSpaceTap), for: .touchUpInside)

        configureKeyButton(backspaceButton, isAlt: true)
        backspaceButton.setImage(UIImage(systemName: "delete.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        backspaceButton.accessibilityLabel = String(localized: "Delete")
        backspaceButton.addTarget(self, action: #selector(handleBackspaceTouchDown), for: .touchDown)
        backspaceButton.addTarget(self, action: #selector(handleBackspaceTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])

        configureKeyButton(returnButton, isAlt: true)
        returnButton.setTitle(String(localized: "Send"), for: .normal)
        returnButton.titleLabel?.font = clampedFont(size: 15, weight: .medium)
        returnButton.addTarget(self, action: #selector(handleReturnTap), for: .touchUpInside)

        [globeButton, commaButton, periodButton, spaceButton, backspaceButton, returnButton].forEach(bottomStack.addArrangedSubview)
    }

    private func setupSubscriptionDrawer() {
        drawerOverlay.isHidden = true
        drawerOverlay.isOpaque = true
        drawerOverlay.clipsToBounds = true

        drawerHeader.translatesAutoresizingMaskIntoConstraints = false
        drawerSeparator.translatesAutoresizingMaskIntoConstraints = false
        drawerScrollView.translatesAutoresizingMaskIntoConstraints = false
        drawerScrollView.showsVerticalScrollIndicator = false
        drawerListStack.translatesAutoresizingMaskIntoConstraints = false
        drawerListStack.axis = .vertical
        drawerListStack.spacing = 2

        drawerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        drawerTitleLabel.text = String(localized: "Select Voice Subscription")
        drawerTitleLabel.font = clampedFont(size: 14, weight: .semibold)
        drawerTitleLabel.textColor = .label
        drawerTitleLabel.lineBreakMode = .byTruncatingTail
        drawerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        drawerCloseButton.translatesAutoresizingMaskIntoConstraints = false
        drawerCloseButton.setTitle(String(localized: "Done"), for: .normal)
        drawerCloseButton.setTitleColor(.label, for: .normal)
        drawerCloseButton.titleLabel?.font = clampedFont(size: 12, weight: .medium)
        drawerCloseButton.backgroundColor = .secondarySystemFill
        drawerCloseButton.layer.cornerRadius = 13
        drawerCloseButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        drawerCloseButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        drawerCloseButton.setContentHuggingPriority(.required, for: .horizontal)
        drawerCloseButton.addTarget(self, action: #selector(handleCloseDrawer), for: .touchUpInside)

        drawerHeader.addSubview(drawerTitleLabel)
        drawerHeader.addSubview(drawerCloseButton)
        drawerScrollView.addSubview(drawerListStack)

        // Inline Guideline 5.1.2(i) first-cloud confirmation view (fits inside exact 272 pt / 216 pt bounds)
        drawerDisclosureContainer.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureContainer.isHidden = true

        drawerDisclosureCard.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureCard.layer.cornerRadius = 16
        drawerDisclosureCard.layer.borderWidth = 0.5

        drawerDisclosureTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureTitleLabel.font = clampedFont(size: 15, weight: .semibold)
        drawerDisclosureTitleLabel.textColor = .label
        drawerDisclosureTitleLabel.textAlignment = .center
        drawerDisclosureTitleLabel.numberOfLines = 1
        drawerDisclosureTitleLabel.lineBreakMode = .byTruncatingTail
        drawerDisclosureTitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        drawerDisclosureBodyLabel.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureBodyLabel.font = clampedFont(size: 12.5, weight: .regular)
        drawerDisclosureBodyLabel.textColor = .secondaryLabel
        drawerDisclosureBodyLabel.textAlignment = .center
        drawerDisclosureBodyLabel.numberOfLines = 3
        drawerDisclosureBodyLabel.adjustsFontSizeToFitWidth = true
        drawerDisclosureBodyLabel.minimumScaleFactor = 0.80
        drawerDisclosureBodyLabel.lineBreakMode = .byTruncatingTail
        drawerDisclosureBodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        drawerDisclosureButtonsStack.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureButtonsStack.axis = .horizontal
        drawerDisclosureButtonsStack.distribution = .fillEqually
        drawerDisclosureButtonsStack.spacing = 10

        drawerDisclosureCancelButton.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureCancelButton.setTitle(String(localized: "Cancel"), for: .normal)
        drawerDisclosureCancelButton.setTitleColor(.label, for: .normal)
        drawerDisclosureCancelButton.titleLabel?.font = clampedFont(size: 14, weight: .semibold)
        drawerDisclosureCancelButton.layer.cornerRadius = metrics.disclosureButtonHeight / 2
        drawerDisclosureCancelButton.layer.borderWidth = 0.5
        drawerDisclosureCancelButton.addTarget(self, action: #selector(handleCancelCloudDisclosure), for: .touchUpInside)

        drawerDisclosureContinueButton.translatesAutoresizingMaskIntoConstraints = false
        drawerDisclosureContinueButton.setTitle(String(localized: "Continue"), for: .normal)
        drawerDisclosureContinueButton.setTitleColor(.white, for: .normal)
        drawerDisclosureContinueButton.backgroundColor = KeyboardPalette.accent
        drawerDisclosureContinueButton.titleLabel?.font = clampedFont(size: 14, weight: .semibold)
        drawerDisclosureContinueButton.layer.cornerRadius = metrics.disclosureButtonHeight / 2
        drawerDisclosureContinueButton.addTarget(self, action: #selector(handleConfirmCloudDisclosure), for: .touchUpInside)

        drawerDisclosureButtonsStack.addArrangedSubview(drawerDisclosureCancelButton)
        drawerDisclosureButtonsStack.addArrangedSubview(drawerDisclosureContinueButton)

        [drawerDisclosureTitleLabel, drawerDisclosureBodyLabel, drawerDisclosureButtonsStack].forEach(drawerDisclosureCard.addSubview)
        drawerDisclosureContainer.addSubview(drawerDisclosureCard)

        [drawerHeader, drawerSeparator, drawerScrollView, drawerDisclosureContainer].forEach(drawerOverlay.addSubview)
    }

    private func setupConstraints() {
        // SINGLE immutable heightAnchor constraint with priority 999 -> strict 0 pt height variance.
        rootHeightConstraint = heightAnchor.constraint(equalToConstant: metrics.totalHeight)
        rootHeightConstraint.priority = UILayoutPriority(999)
        topBarHeightConstraint = topBarContainer.heightAnchor.constraint(equalToConstant: metrics.topBarHeight)
        topNormalRowTopConstraint = topNormalRow.topAnchor.constraint(equalTo: topBarContainer.topAnchor, constant: 6)
        subscriptionToSettingsTrailing = subscriptionPill.trailingAnchor.constraint(lessThanOrEqualTo: settingsButton.leadingAnchor, constant: -8)
        subscriptionToTimerTrailing = subscriptionPill.trailingAnchor.constraint(lessThanOrEqualTo: timerPill.leadingAnchor, constant: -8)
        subscriptionToActionTrailing = subscriptionPill.trailingAnchor.constraint(lessThanOrEqualTo: topActionPill.leadingAnchor, constant: -8)

        let chevronWidthConstraint = subscriptionChevron.widthAnchor.constraint(equalToConstant: 11)
        chevronWidthConstraint.priority = UILayoutPriority(999)
        let chevronHeightConstraint = subscriptionChevron.heightAnchor.constraint(equalToConstant: 11)
        chevronHeightConstraint.priority = UILayoutPriority(999)
        let globeWidthConstraint = globeButton.widthAnchor.constraint(equalToConstant: 42)
        globeWidthConstraint.priority = UILayoutPriority(999)
        bottomRowHeightConstraint = bottomRowContainer.heightAnchor.constraint(equalToConstant: metrics.bottomRowHeight)
        livePreviewHeightConstraint = livePreviewCard.heightAnchor.constraint(equalToConstant: metrics.livePreviewHeight)
        micWidthConstraint = micButton.widthAnchor.constraint(equalToConstant: metrics.micButtonSize)
        micHeightConstraint = micButton.heightAnchor.constraint(equalToConstant: metrics.micButtonSize)
        micHaloWidthConstraint = micHaloView.widthAnchor.constraint(equalToConstant: metrics.micButtonSize + 16)
        micHaloHeightConstraint = micHaloView.heightAnchor.constraint(equalToConstant: metrics.micButtonSize + 16)
        micCaptionTopConstraint = micCaptionLabel.topAnchor.constraint(equalTo: micButton.bottomAnchor, constant: 12)

        recordingBottomConstraint = recordingContainer.bottomAnchor.constraint(equalTo: centerStageContainer.bottomAnchor, constant: -8)
        recCancelBottomConstraint = recCancelButton.bottomAnchor.constraint(equalTo: recordingContainer.bottomAnchor, constant: -6)
        recCancelWidthConstraint = recCancelButton.widthAnchor.constraint(equalToConstant: metrics.recCancelSize)
        recCancelHeightConstraint = recCancelButton.heightAnchor.constraint(equalToConstant: metrics.recCancelSize)
        recDoneWidthConstraint = recDoneButton.widthAnchor.constraint(equalToConstant: metrics.recDoneSize)
        recDoneHeightConstraint = recDoneButton.heightAnchor.constraint(equalToConstant: metrics.recDoneSize)

        polishingTopConstraint = polishingContainer.topAnchor.constraint(equalTo: centerStageContainer.topAnchor, constant: 6)
        polishingBottomConstraint = polishingContainer.bottomAnchor.constraint(equalTo: centerStageContainer.bottomAnchor, constant: -8)
        polishDraftTopConstraint = polishDraftCard.topAnchor.constraint(equalTo: polishingContainer.topAnchor, constant: 6)
        polishDraftMaxHeightConstraint = polishDraftCard.heightAnchor.constraint(lessThanOrEqualToConstant: metrics.polishDraftMaxHeight)
        polishDraftLabelTopConstraint = polishDraftLabel.topAnchor.constraint(equalTo: polishDraftCard.topAnchor, constant: 8)
        polishDraftLabelBottomConstraint = polishDraftLabel.bottomAnchor.constraint(equalTo: polishDraftCard.bottomAnchor, constant: -8)
        polishPillTopConstraint = polishPill.topAnchor.constraint(equalTo: polishDraftCard.bottomAnchor, constant: 14)
        polishPillHeightConstraint = polishPill.heightAnchor.constraint(equalToConstant: metrics.polishPillHeight)

        noticeTitleTopConstraint = noticeTitleLabel.topAnchor.constraint(equalTo: noticeCard.topAnchor, constant: 12)
        noticeDescTopConstraint = noticeDescLabel.topAnchor.constraint(equalTo: noticeTitleLabel.bottomAnchor, constant: 5)
        noticeCTATopConstraint = noticeCTAButton.topAnchor.constraint(equalTo: noticeDescLabel.bottomAnchor, constant: 9)
        noticeCTAHeightConstraint = noticeCTAButton.heightAnchor.constraint(equalToConstant: metrics.noticeCTAHeight)
        noticeCTABottomConstraint = noticeCTAButton.bottomAnchor.constraint(equalTo: noticeCard.bottomAnchor, constant: -12)

        drawerHeaderHeightConstraint = drawerHeader.heightAnchor.constraint(equalToConstant: metrics.drawerHeaderHeight)
        disclosureTitleTopConstraint = drawerDisclosureTitleLabel.topAnchor.constraint(equalTo: drawerDisclosureCard.topAnchor, constant: 14)
        disclosureBodyTopConstraint = drawerDisclosureBodyLabel.topAnchor.constraint(equalTo: drawerDisclosureTitleLabel.bottomAnchor, constant: 6)
        disclosureButtonsTopConstraint = drawerDisclosureButtonsStack.topAnchor.constraint(equalTo: drawerDisclosureBodyLabel.bottomAnchor, constant: 14)
        disclosureButtonsHeightConstraint = drawerDisclosureButtonsStack.heightAnchor.constraint(equalToConstant: metrics.disclosureButtonHeight)
        disclosureButtonsBottomConstraint = drawerDisclosureButtonsStack.bottomAnchor.constraint(equalTo: drawerDisclosureCard.bottomAnchor, constant: -14)

        NSLayoutConstraint.activate([
            rootHeightConstraint,

            topBorderView.topAnchor.constraint(equalTo: topAnchor),
            topBorderView.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorderView.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorderView.heightAnchor.constraint(equalToConstant: 0.5),

            topBarContainer.topAnchor.constraint(equalTo: topAnchor),
            topBarContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBarContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBarHeightConstraint,

            bottomRowContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomRowContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomRowContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomRowHeightConstraint,

            centerStageContainer.topAnchor.constraint(equalTo: topBarContainer.bottomAnchor),
            centerStageContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            centerStageContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            centerStageContainer.bottomAnchor.constraint(equalTo: bottomRowContainer.topAnchor),

            // Top bar normal
            topNormalRowTopConstraint,
            topNormalRow.leadingAnchor.constraint(equalTo: topBarContainer.leadingAnchor, constant: 10),
            topNormalRow.trailingAnchor.constraint(equalTo: topBarContainer.trailingAnchor, constant: -10),
            topNormalRow.bottomAnchor.constraint(equalTo: topBarContainer.bottomAnchor, constant: -4),

            subscriptionPill.leadingAnchor.constraint(equalTo: topNormalRow.leadingAnchor),
            subscriptionPill.centerYAnchor.constraint(equalTo: topNormalRow.centerYAnchor),
            subscriptionPill.heightAnchor.constraint(equalToConstant: 32),
            subscriptionToSettingsTrailing,

            subscriptionPillStack.leadingAnchor.constraint(equalTo: subscriptionPill.leadingAnchor, constant: 10),
            subscriptionPillStack.trailingAnchor.constraint(equalTo: subscriptionPill.trailingAnchor, constant: -10),
            subscriptionPillStack.centerYAnchor.constraint(equalTo: subscriptionPill.centerYAnchor),

            subscriptionDot.widthAnchor.constraint(equalToConstant: 7),
            subscriptionDot.heightAnchor.constraint(equalToConstant: 7),

            chevronWidthConstraint,
            chevronHeightConstraint,

            settingsButton.trailingAnchor.constraint(equalTo: topNormalRow.trailingAnchor),
            settingsButton.centerYAnchor.constraint(equalTo: topNormalRow.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 32),
            settingsButton.heightAnchor.constraint(equalToConstant: 32),

            timerPill.trailingAnchor.constraint(equalTo: topNormalRow.trailingAnchor),
            timerPill.centerYAnchor.constraint(equalTo: topNormalRow.centerYAnchor),
            timerPill.heightAnchor.constraint(equalToConstant: 30),

            timerLiveDot.leadingAnchor.constraint(equalTo: timerPill.leadingAnchor, constant: 10),
            timerLiveDot.centerYAnchor.constraint(equalTo: timerPill.centerYAnchor),
            timerLiveDot.widthAnchor.constraint(equalToConstant: 7),
            timerLiveDot.heightAnchor.constraint(equalToConstant: 7),

            timerValueLabel.leadingAnchor.constraint(equalTo: timerLiveDot.trailingAnchor, constant: 6),
            timerValueLabel.trailingAnchor.constraint(equalTo: timerPill.trailingAnchor, constant: -10),
            timerValueLabel.centerYAnchor.constraint(equalTo: timerPill.centerYAnchor),

            topActionPill.trailingAnchor.constraint(equalTo: topNormalRow.trailingAnchor),
            topActionPill.centerYAnchor.constraint(equalTo: topNormalRow.centerYAnchor),
            topActionPill.heightAnchor.constraint(equalToConstant: 30),

            // Top bar recovery banner
            recoveryBanner.centerYAnchor.constraint(equalTo: topBarContainer.centerYAnchor),
            recoveryBanner.leadingAnchor.constraint(equalTo: topBarContainer.leadingAnchor, constant: 10),
            recoveryBanner.trailingAnchor.constraint(equalTo: topBarContainer.trailingAnchor, constant: -10),
            recoveryBanner.heightAnchor.constraint(equalToConstant: 32),

            recoveryBannerLabel.leadingAnchor.constraint(equalTo: recoveryBanner.leadingAnchor, constant: 12),
            recoveryBannerLabel.centerYAnchor.constraint(equalTo: recoveryBanner.centerYAnchor),
            recoveryBannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: recoveryApplyButton.leadingAnchor, constant: -8),

            recoveryDismissButton.trailingAnchor.constraint(equalTo: recoveryBanner.trailingAnchor, constant: -6),
            recoveryDismissButton.centerYAnchor.constraint(equalTo: recoveryBanner.centerYAnchor),
            recoveryDismissButton.widthAnchor.constraint(equalToConstant: 26),
            recoveryDismissButton.heightAnchor.constraint(equalToConstant: 26),

            recoveryApplyButton.trailingAnchor.constraint(equalTo: recoveryDismissButton.leadingAnchor, constant: -4),
            recoveryApplyButton.centerYAnchor.constraint(equalTo: recoveryBanner.centerYAnchor),
            recoveryApplyButton.heightAnchor.constraint(equalToConstant: 24),

            // Ready stage
            readyContainer.topAnchor.constraint(equalTo: centerStageContainer.topAnchor),
            readyContainer.leadingAnchor.constraint(equalTo: centerStageContainer.leadingAnchor, constant: 16),
            readyContainer.trailingAnchor.constraint(equalTo: centerStageContainer.trailingAnchor, constant: -16),
            readyContainer.bottomAnchor.constraint(equalTo: centerStageContainer.bottomAnchor),

            micButton.centerXAnchor.constraint(equalTo: readyContainer.centerXAnchor),
            micButton.centerYAnchor.constraint(equalTo: readyContainer.centerYAnchor, constant: -12),
            micWidthConstraint,
            micHeightConstraint,

            micHaloView.centerXAnchor.constraint(equalTo: micButton.centerXAnchor),
            micHaloView.centerYAnchor.constraint(equalTo: micButton.centerYAnchor),
            micHaloWidthConstraint,
            micHaloHeightConstraint,

            micCaptionTopConstraint,
            micCaptionLabel.leadingAnchor.constraint(equalTo: readyContainer.leadingAnchor),
            micCaptionLabel.trailingAnchor.constraint(equalTo: readyContainer.trailingAnchor),

            // Recording stage
            recordingContainer.topAnchor.constraint(equalTo: centerStageContainer.topAnchor, constant: 4),
            recordingContainer.leadingAnchor.constraint(equalTo: centerStageContainer.leadingAnchor, constant: 16),
            recordingContainer.trailingAnchor.constraint(equalTo: centerStageContainer.trailingAnchor, constant: -16),
            recordingBottomConstraint,

            livePreviewCard.topAnchor.constraint(equalTo: recordingContainer.topAnchor),
            livePreviewCard.leadingAnchor.constraint(equalTo: recordingContainer.leadingAnchor),
            livePreviewCard.trailingAnchor.constraint(equalTo: recordingContainer.trailingAnchor),
            livePreviewHeightConstraint,

            livePreviewTextView.topAnchor.constraint(equalTo: livePreviewCard.topAnchor),
            livePreviewTextView.leadingAnchor.constraint(equalTo: livePreviewCard.leadingAnchor),
            livePreviewTextView.trailingAnchor.constraint(equalTo: livePreviewCard.trailingAnchor),
            livePreviewTextView.bottomAnchor.constraint(equalTo: livePreviewCard.bottomAnchor),

            recCancelButton.leadingAnchor.constraint(equalTo: recordingContainer.leadingAnchor, constant: 4),
            recCancelBottomConstraint,
            recCancelWidthConstraint,
            recCancelHeightConstraint,

            recDoneButton.trailingAnchor.constraint(equalTo: recordingContainer.trailingAnchor, constant: -4),
            recDoneButton.centerYAnchor.constraint(equalTo: recCancelButton.centerYAnchor),
            recDoneWidthConstraint,
            recDoneHeightConstraint,

            waveformView.leadingAnchor.constraint(equalTo: recCancelButton.trailingAnchor, constant: 12),
            waveformView.trailingAnchor.constraint(equalTo: recDoneButton.leadingAnchor, constant: -12),
            waveformView.centerYAnchor.constraint(equalTo: recCancelButton.centerYAnchor),
            waveformView.heightAnchor.constraint(equalToConstant: 44),

            // Polishing stage
            polishingTopConstraint,
            polishingContainer.leadingAnchor.constraint(equalTo: centerStageContainer.leadingAnchor, constant: 16),
            polishingContainer.trailingAnchor.constraint(equalTo: centerStageContainer.trailingAnchor, constant: -16),
            polishingBottomConstraint,

            polishDraftTopConstraint,
            polishDraftCard.leadingAnchor.constraint(equalTo: polishingContainer.leadingAnchor),
            polishDraftCard.trailingAnchor.constraint(equalTo: polishingContainer.trailingAnchor),
            polishDraftMaxHeightConstraint,

            polishDraftLabelTopConstraint,
            polishDraftLabel.leadingAnchor.constraint(equalTo: polishDraftCard.leadingAnchor, constant: 12),
            polishDraftLabel.trailingAnchor.constraint(equalTo: polishDraftCard.trailingAnchor, constant: -12),
            polishDraftLabelBottomConstraint,

            polishPillTopConstraint,
            polishPill.centerXAnchor.constraint(equalTo: polishingContainer.centerXAnchor),
            polishPillHeightConstraint,
            polishPill.leadingAnchor.constraint(greaterThanOrEqualTo: polishingContainer.leadingAnchor),
            polishPill.trailingAnchor.constraint(lessThanOrEqualTo: polishingContainer.trailingAnchor),
            polishPill.bottomAnchor.constraint(lessThanOrEqualTo: polishingContainer.bottomAnchor),

            polishSpinner.leadingAnchor.constraint(equalTo: polishPill.leadingAnchor, constant: 14),
            polishSpinner.centerYAnchor.constraint(equalTo: polishPill.centerYAnchor),

            polishStatusLabel.leadingAnchor.constraint(equalTo: polishSpinner.trailingAnchor, constant: 8),
            polishStatusLabel.trailingAnchor.constraint(equalTo: polishPill.trailingAnchor, constant: -16),
            polishStatusLabel.centerYAnchor.constraint(equalTo: polishPill.centerYAnchor),

            // Notice card (noaccess / fallback)
            noticeCard.centerYAnchor.constraint(equalTo: centerStageContainer.centerYAnchor),
            noticeCard.leadingAnchor.constraint(equalTo: centerStageContainer.leadingAnchor, constant: 16),
            noticeCard.trailingAnchor.constraint(equalTo: centerStageContainer.trailingAnchor, constant: -16),
            noticeCard.heightAnchor.constraint(lessThanOrEqualTo: centerStageContainer.heightAnchor, constant: -8),

            noticeTitleTopConstraint,
            noticeTitleLabel.leadingAnchor.constraint(equalTo: noticeCard.leadingAnchor, constant: 16),
            noticeTitleLabel.trailingAnchor.constraint(equalTo: noticeCard.trailingAnchor, constant: -16),

            noticeDescTopConstraint,
            noticeDescLabel.leadingAnchor.constraint(equalTo: noticeCard.leadingAnchor, constant: 14),
            noticeDescLabel.trailingAnchor.constraint(equalTo: noticeCard.trailingAnchor, constant: -14),

            noticeCTATopConstraint,
            noticeCTAButton.centerXAnchor.constraint(equalTo: noticeCard.centerXAnchor),
            noticeCTAHeightConstraint,
            noticeCTABottomConstraint,

            // Bottom utility row
            bottomStack.topAnchor.constraint(equalTo: bottomRowContainer.topAnchor, constant: 4),
            bottomStack.leadingAnchor.constraint(equalTo: bottomRowContainer.leadingAnchor, constant: 6),
            bottomStack.trailingAnchor.constraint(equalTo: bottomRowContainer.trailingAnchor, constant: -6),
            bottomStack.bottomAnchor.constraint(equalTo: bottomRowContainer.bottomAnchor, constant: -6),

            globeWidthConstraint,
            commaButton.widthAnchor.constraint(equalToConstant: 42),
            periodButton.widthAnchor.constraint(equalToConstant: 42),
            backspaceButton.widthAnchor.constraint(equalToConstant: 52),
            returnButton.widthAnchor.constraint(equalToConstant: 74),

            // Inline subscription drawer pinned strictly inside 272 pt / 216 pt root container
            drawerOverlay.topAnchor.constraint(equalTo: topAnchor),
            drawerOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            drawerOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            drawerOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            drawerHeader.topAnchor.constraint(equalTo: drawerOverlay.topAnchor),
            drawerHeader.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor),
            drawerHeader.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),
            drawerHeaderHeightConstraint,

            drawerTitleLabel.leadingAnchor.constraint(equalTo: drawerHeader.leadingAnchor, constant: 14),
            drawerTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: drawerCloseButton.leadingAnchor, constant: -8),
            drawerTitleLabel.centerYAnchor.constraint(equalTo: drawerHeader.centerYAnchor),

            drawerCloseButton.trailingAnchor.constraint(equalTo: drawerHeader.trailingAnchor, constant: -10),
            drawerCloseButton.centerYAnchor.constraint(equalTo: drawerHeader.centerYAnchor),
            drawerCloseButton.heightAnchor.constraint(equalToConstant: 26),

            drawerSeparator.topAnchor.constraint(equalTo: drawerHeader.bottomAnchor),
            drawerSeparator.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor),
            drawerSeparator.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),
            drawerSeparator.heightAnchor.constraint(equalToConstant: 0.5),

            drawerScrollView.topAnchor.constraint(equalTo: drawerSeparator.bottomAnchor),
            drawerScrollView.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor),
            drawerScrollView.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),
            drawerScrollView.bottomAnchor.constraint(equalTo: drawerOverlay.bottomAnchor),

            drawerListStack.topAnchor.constraint(equalTo: drawerScrollView.contentLayoutGuide.topAnchor, constant: 4),
            drawerListStack.leadingAnchor.constraint(equalTo: drawerScrollView.contentLayoutGuide.leadingAnchor, constant: 8),
            drawerListStack.trailingAnchor.constraint(equalTo: drawerScrollView.contentLayoutGuide.trailingAnchor, constant: -8),
            drawerListStack.bottomAnchor.constraint(equalTo: drawerScrollView.contentLayoutGuide.bottomAnchor, constant: -6),
            drawerListStack.widthAnchor.constraint(equalTo: drawerScrollView.frameLayoutGuide.widthAnchor, constant: -16),

            drawerDisclosureContainer.topAnchor.constraint(equalTo: drawerSeparator.bottomAnchor),
            drawerDisclosureContainer.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor),
            drawerDisclosureContainer.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),
            drawerDisclosureContainer.bottomAnchor.constraint(equalTo: drawerOverlay.bottomAnchor),

            drawerDisclosureCard.centerYAnchor.constraint(equalTo: drawerDisclosureContainer.centerYAnchor),
            drawerDisclosureCard.leadingAnchor.constraint(equalTo: drawerDisclosureContainer.leadingAnchor, constant: 14),
            drawerDisclosureCard.trailingAnchor.constraint(equalTo: drawerDisclosureContainer.trailingAnchor, constant: -14),
            drawerDisclosureCard.topAnchor.constraint(greaterThanOrEqualTo: drawerDisclosureContainer.topAnchor, constant: 6),
            drawerDisclosureCard.bottomAnchor.constraint(lessThanOrEqualTo: drawerDisclosureContainer.bottomAnchor, constant: -6),

            disclosureTitleTopConstraint,
            drawerDisclosureTitleLabel.leadingAnchor.constraint(equalTo: drawerDisclosureCard.leadingAnchor, constant: 14),
            drawerDisclosureTitleLabel.trailingAnchor.constraint(equalTo: drawerDisclosureCard.trailingAnchor, constant: -14),

            disclosureBodyTopConstraint,
            drawerDisclosureBodyLabel.leadingAnchor.constraint(equalTo: drawerDisclosureCard.leadingAnchor, constant: 14),
            drawerDisclosureBodyLabel.trailingAnchor.constraint(equalTo: drawerDisclosureCard.trailingAnchor, constant: -14),

            disclosureButtonsTopConstraint,
            drawerDisclosureButtonsStack.leadingAnchor.constraint(equalTo: drawerDisclosureCard.leadingAnchor, constant: 14),
            drawerDisclosureButtonsStack.trailingAnchor.constraint(equalTo: drawerDisclosureCard.trailingAnchor, constant: -14),
            disclosureButtonsHeightConstraint,
            disclosureButtonsBottomConstraint,
        ])
    }

    // MARK: - Styling & Helpers

    private func applyPalette() {
        backgroundColor = KeyboardPalette.background
        topBorderView.backgroundColor = KeyboardPalette.border
        subscriptionPill.backgroundColor = KeyboardPalette.pillFill
        subscriptionPill.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        settingsButton.backgroundColor = KeyboardPalette.pillFill
        settingsButton.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        timerPill.backgroundColor = KeyboardPalette.accentSoft
        timerValueLabel.textColor = KeyboardPalette.accentInk
        recoveryBanner.backgroundColor = KeyboardPalette.pillFill
        recoveryBanner.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        micHaloView.backgroundColor = KeyboardPalette.accentSoft

        livePreviewCard.backgroundColor = KeyboardPalette.surface
        livePreviewCard.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        recCancelButton.backgroundColor = KeyboardPalette.keyFill
        recCancelButton.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor

        polishDraftCard.backgroundColor = KeyboardPalette.surface
        polishDraftCard.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        polishPill.backgroundColor = KeyboardPalette.surface
        polishPill.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor

        noticeCard.backgroundColor = KeyboardPalette.surface
        noticeCard.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor

        drawerOverlay.backgroundColor = KeyboardPalette.sheetBackground
        drawerSeparator.backgroundColor = KeyboardPalette.border
        drawerDisclosureCard.backgroundColor = KeyboardPalette.surface
        drawerDisclosureCard.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        drawerDisclosureCancelButton.backgroundColor = KeyboardPalette.pillFill
        drawerDisclosureCancelButton.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor

        let shadowColor = KeyboardPalette.keyShadow.resolvedColor(with: traitCollection).cgColor
        for btn in [commaButton, periodButton, spaceButton] {
            btn.backgroundColor = KeyboardPalette.keyFill
            btn.layer.shadowColor = shadowColor
        }
        for btn in [globeButton, backspaceButton] {
            btn.backgroundColor = KeyboardPalette.altKeyFill
            btn.layer.shadowColor = shadowColor
        }
        returnButton.layer.shadowColor = shadowColor
        if !currentSnapshot.hasDocumentText {
            returnButton.backgroundColor = KeyboardPalette.altKeyFill
        }
    }

    private func configureKeyButton(_ button: UIButton, isAlt: Bool) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.layer.cornerRadius = 9
        button.backgroundColor = isAlt ? KeyboardPalette.altKeyFill : KeyboardPalette.keyFill
        button.setTitleColor(.label, for: .normal)
        button.tintColor = .label
        button.layer.shadowOpacity = 1
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
    }

    private func configureTopActionPill(title: String, isNeutral: Bool) {
        topActionPill.setTitle(title, for: .normal)
        if isNeutral {
            topActionPill.backgroundColor = KeyboardPalette.pillFill
            topActionPill.setTitleColor(.secondaryLabel, for: .normal)
            topActionPill.layer.borderWidth = 0.5
            topActionPill.layer.borderColor = KeyboardPalette.border.resolvedColor(with: traitCollection).cgColor
        } else {
            topActionPill.backgroundColor = KeyboardPalette.accentSoft
            topActionPill.setTitleColor(KeyboardPalette.accentInk, for: .normal)
            topActionPill.layer.borderWidth = 0
        }
    }

    private func updateLivePreviewText(stable: String, volatile: String) {
        let font = clampedFont(size: 14, weight: .regular)
        let attributed = NSMutableAttributedString()
        if stable.isEmpty && volatile.isEmpty {
            attributed.append(NSAttributedString(
                string: String(localized: "Listening..."),
                attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel],
            ))
        } else {
            if !stable.isEmpty {
                attributed.append(NSAttributedString(
                    string: stable,
                    attributes: [.font: font, .foregroundColor: UIColor.label],
                ))
            }
            if !volatile.isEmpty {
                attributed.append(NSAttributedString(
                    string: volatile,
                    attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel],
                ))
            }
        }
        livePreviewTextView.attributedText = attributed
        livePreviewTextView.layoutIfNeeded()
        let fittedHeight = livePreviewTextView.sizeThatFits(
            CGSize(width: max(1, livePreviewTextView.bounds.width), height: .greatestFiniteMagnitude),
        ).height
        let contentHeight = max(livePreviewTextView.contentSize.height, fittedHeight)
        let maxOffset = max(0, contentHeight - livePreviewTextView.bounds.height)
        livePreviewTextView.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
    }

    private func rebuildDrawerOptions(options: [KeyboardSubscriptionOption], selected: KeyboardSubscriptionOption) {
        testDrawerRebuildCount += 1
        drawerListStack.arrangedSubviews.forEach { view in
            drawerListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        drawerOptionButtons = []

        for option in options {
            let isSelected = option.id == selected.id
            let row = makeDrawerOptionRow(option: option, isSelected: isSelected)
            drawerListStack.addArrangedSubview(row)
            drawerOptionButtons.append(row)
        }
    }

    private func updateDrawerDisclosureState(pendingAccount: KeyboardSubscriptionAccount?) {
        let showingDisclosure = pendingAccount != nil
        drawerScrollView.isHidden = showingDisclosure
        drawerDisclosureContainer.isHidden = !showingDisclosure
        if let account = pendingAccount {
            let providerTitle = account.provider.title
            drawerDisclosureTitleLabel.text = String(format: String(localized: "Send Speech Data to %@"), providerTitle)
            drawerDisclosureBodyLabel.text = String(
                format: String(localized: "When you stop speaking, audio or draft text is sent to %@ for polishing. On-device text is always kept if polishing fails."),
                providerTitle,
            )
        }
    }

    private func makeDrawerOptionRow(option: KeyboardSubscriptionOption, isSelected: Bool) -> UIButton {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = isSelected ? KeyboardPalette.accentSoft : .clear
        button.layer.cornerRadius = 10
        button.accessibilityLabel = option.displayName
        button.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        button.addAction(UIAction { [weak self] _ in
            self?.callbacks.onSelectSubscription(option)
        }, for: .touchUpInside)

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = option.displayName
        titleLabel.font = clampedFont(size: 14, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isUserInteractionEnabled = false

        let metaLabel = UILabel()
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.text = Self.drawerMetaText(for: option)
        metaLabel.font = clampedFont(size: 11.5, weight: .regular)
        metaLabel.textColor = .secondaryLabel
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.isUserInteractionEnabled = false

        let checkView = UIImageView(image: UIImage(
            systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold),
        ))
        checkView.translatesAutoresizingMaskIntoConstraints = false
        checkView.tintColor = KeyboardPalette.accentInk
        checkView.isHidden = !isSelected
        checkView.isUserInteractionEnabled = false

        [titleLabel, metaLabel, checkView].forEach(button.addSubview)

        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: 44),

            titleLabel.topAnchor.constraint(equalTo: button.topAnchor, constant: 6),
            titleLabel.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: checkView.leadingAnchor, constant: -8),

            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            metaLabel.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 10),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: checkView.leadingAnchor, constant: -8),

            checkView.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -10),
            checkView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 16),
            checkView.heightAnchor.constraint(equalToConstant: 16),
        ])
        return button
    }

    private static func drawerMetaText(for option: KeyboardSubscriptionOption) -> String {
        switch option.processingMode {
        case .systemOnly:
            String(localized: "Runs fully on this device, works offline")
        case .nativeAudio:
            String(localized: "Direct multimodal audio transcription and polishing")
        case .textPolish:
            String(localized: "Live on-device dictation with automatic text polishing")
        }
    }

    private func fallbackDescription(for reason: KeyboardFallbackReason?) -> String {
        switch reason {
        case .lowMemory:
            String(localized: "Available memory is currently low. Record in FlowDown or keep using the keys below.")
        case .microphonePermission:
            String(localized: "Microphone permission is needed in FlowDown first. Basic keys below remain available.")
        case .handshakeTimeout, .lockdownOrUnavailable, nil:
            String(localized: "Lockdown Mode or system limits blocked inline recording. Record in FlowDown or use the keys below.")
        }
    }

    private func clampedFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        let scaled = UIFontMetrics.default.scaledFont(for: base, maximumPointSize: size + 2)
        return scaled
    }

    static func localizedPunctuationPair(preferredLanguage: String? = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first) -> (comma: String, period: String) {
        let lang = (preferredLanguage ?? "en").lowercased()
        if lang.hasPrefix("zh") {
            return ("\u{FF0C}", "\u{3002}")
        }
        if lang.hasPrefix("ja") {
            return ("\u{3001}", "\u{3002}")
        }
        return (",", ".")
    }

    // MARK: - Actions

    @objc private func handleSubscriptionPillTap() {
        guard currentSnapshot.areBottomKeysInteractive, currentSnapshot.visualState != .noaccess else { return }
        callbacks.onOpenSwitcher()
    }

    @objc private func handleCloseDrawer() {
        callbacks.onCloseSwitcher()
    }

    @objc private func handleCancelCloudDisclosure() {
        callbacks.onCancelCloudDisclosure()
    }

    @objc private func handleConfirmCloudDisclosure() {
        callbacks.onConfirmCloudDisclosure()
    }

    @objc private func handleSettingsTap() {
        callbacks.onOpenSettings()
    }

    @objc private func handleTopActionTap() {
        if currentSnapshot.visualState == .polishing {
            callbacks.onUseRawNow()
        } else if currentSnapshot.visualState == .done {
            callbacks.onToggleRevert()
        }
    }

    @objc private func handleMicAccessibilityTap() {
        guard micPressStartedAt == nil else { return }
        callbacks.onMicTap()
    }

    @objc private func handleMicPressGesture(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard !readyContainer.isHidden else { return }
            let location = gesture.location(in: micButton)
            guard micButton.bounds.insetBy(dx: -8, dy: -8).contains(location) else { return }
            micPressStartedAt = Date()
            didStartHoldRecording = true
            UIView.animate(withDuration: 0.12) {
                self.micButton.transform = CGAffineTransform(scaleX: 0.93, y: 0.93)
            }
            callbacks.onMicHoldStart()
        case .ended, .cancelled, .failed:
            guard didStartHoldRecording else { return }
            UIView.animate(withDuration: 0.14) {
                self.micButton.transform = .identity
            }
            let elapsed = micPressStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            micPressStartedAt = nil
            didStartHoldRecording = false
            if gesture.state == .ended, elapsed >= 0.45 {
                callbacks.onMicHoldRelease()
            }
        default:
            break
        }
    }

    @objc private func handleCancelRecording() {
        callbacks.onCancelRecording()
    }

    @objc private func handleFinishRecording() {
        callbacks.onFinishRecording()
    }

    @objc private func handleNoticeCTATap() {
        if currentSnapshot.visualState == .noaccess {
            callbacks.onOpenNoAccessSettings()
        } else {
            callbacks.onOpenFallbackInApp()
        }
    }

    @objc private func handleRecoveryApply() {
        callbacks.onApplyRecovery()
    }

    @objc private func handleRecoveryDismiss() {
        callbacks.onDismissRecovery()
    }

    @objc private func handleGlobeTap() {
        callbacks.onNextKeyboard()
    }

    @objc private func handleCommaTap() {
        callbacks.onInsertText(commaButton.currentTitle ?? ",")
    }

    @objc private func handlePeriodTap() {
        callbacks.onInsertText(periodButton.currentTitle ?? ".")
    }

    @objc private func handleSpaceTap() {
        callbacks.onInsertText(" ")
    }

    @objc private func handleBackspaceTouchDown() {
        guard currentSnapshot.areBottomKeysInteractive else { return }
        stopBackspaceTimers()
        isBackspacePressed = true
        backspacePressToken &+= 1
        let token = backspacePressToken
        callbacks.onBackspace()
        let delayTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backspacePressToken == token,
                      self.isBackspacePressed,
                      self.backspaceButton.isHighlighted || !self.backspaceButton.isTracking,
                      self.currentSnapshot.areBottomKeysInteractive,
                      self.window != nil
                else {
                    self?.stopBackspaceTimers()
                    return
                }
                let repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.backspacePressToken == token,
                              self.isBackspacePressed,
                              self.backspaceButton.isHighlighted || !self.backspaceButton.isTracking,
                              self.currentSnapshot.areBottomKeysInteractive,
                              self.window != nil
                        else {
                            self?.stopBackspaceTimers()
                            return
                        }
                        self.callbacks.onBackspace()
                    }
                }
                RunLoop.main.add(repeatTimer, forMode: .common)
                self.backspaceRepeatTimer = repeatTimer
            }
        }
        RunLoop.main.add(delayTimer, forMode: .common)
        backspaceDelayTimer = delayTimer
    }

    @objc private func handleBackspaceTouchUp() {
        stopBackspaceTimers()
    }

    private func stopBackspaceTimers() {
        isBackspacePressed = false
        backspacePressToken &+= 1
        backspaceDelayTimer?.invalidate()
        backspaceDelayTimer = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }

    @objc private func handleReturnTap() {
        callbacks.onReturn()
    }
}

extension FlowDownKeyboardView: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer.view === centerStageContainer else { return true }
        guard !readyContainer.isHidden else { return false }
        let point = gestureRecognizer.location(in: micButton)
        return micButton.bounds.insetBy(dx: -8, dy: -8).contains(point)
    }
}
