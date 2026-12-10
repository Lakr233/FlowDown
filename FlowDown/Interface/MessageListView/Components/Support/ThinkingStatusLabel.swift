import LitextAnimation
import UIKit

final class ThinkingStatusLabel: LTXAnimatableLabel {
    private static let minimumInterval: TimeInterval = 1
    var font = UIFont.preferredFont(forTextStyle: .body) { didSet { if font != oldValue { updateText(animated: false) } } }
    var textColor: UIColor = .label { didSet { if textColor != oldValue { updateText(animated: false) } } }
    var text: String? { didSet { requestText() } }
    var isThinking = false { didSet { if isThinking != oldValue { updateShimmer() } } }
    var onShownTextChange: (() -> Void)?
    var shownTextWidth: CGFloat { ceil(NSAttributedString(string: shown ?? "", attributes: [.font: font]).size().width) }

    private var shown: String?
    private var shownIdentity: AnyHashable?
    private var lastChange: Date = .distantPast
    private var pending: DispatchWorkItem?
    private let shimmer = ShimmerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        animator = LTXNumericTransitionAnimator()
        animationPolicy = LTXNumericTransitionAnimator.policy
        isSelectable = false
        isAccessibilityElement = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateShimmer), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func reset() {
        pending?.cancel()
        pending = nil
        animationIdentity = nil
        shownIdentity = nil
        lastChange = .distantPast
        text = nil
    }

    private func requestText() {
        guard text != shown || pending != nil else { return }
        pending?.cancel()
        pending = nil
        guard window != nil, shownIdentity == animationIdentity else {
            show(animated: false)
            return
        }
        let wait = lastChange.addingTimeInterval(Self.minimumInterval).timeIntervalSinceNow
        guard wait > 0 else {
            show(animated: true)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending = nil
            show(animated: window != nil)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    private func show(animated: Bool) {
        shownIdentity = animationIdentity
        guard text != shown else { return }
        shown = text
        if animated { lastChange = Date() }
        updateText(animated: animated)
    }

    private func updateText(animated: Bool) {
        let color = layer.mask == nil ? textColor.withAlphaComponent(0.5) : textColor
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if laysOutRightToLeft { attributes[.paragraphStyle] = NSMutableParagraphStyle().with { $0.alignment = .right } }
        setAttributedText(NSAttributedString(string: shown ?? "", attributes: attributes), animated: animated && !UIAccessibility.isReduceMotionEnabled)
        setNeedsLayout()
        onShownTextChange?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        shimmer.fit(width: shownTextWidth, in: bounds, rightToLeft: laysOutRightToLeft)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateShimmer()
    }

    @objc private func updateShimmer() {
        shimmer.stop()
        let shimmers = isThinking && window != nil && !UIAccessibility.isReduceMotionEnabled
        if shimmers != (layer.mask != nil) {
            layer.mask = shimmers ? shimmer : nil
            updateText(animated: false)
        }
        if shimmers { shimmer.start() }
    }
}

final class ShimmerLayer: CAGradientLayer {
    override init() {
        super.init()
        startPoint = CGPoint(x: 0, y: 0.5)
        endPoint = CGPoint(x: 1, y: 0.5)
        let dim = UIColor.white.withAlphaComponent(0.5).cgColor
        colors = [dim, UIColor.white.cgColor, dim]
        locations = [0, 0, 0]
    }
    override init(layer: Any) { super.init(layer: layer) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func start() {
        add(CABasicAnimation(keyPath: "locations").with {
            $0.fromValue = [-0.4, -0.2, 0]
            $0.toValue = [1, 1.2, 1.4]
            $0.duration = 1.5
            $0.repeatCount = .infinity
            $0.isRemovedOnCompletion = false
        }, forKey: "shimmer")
    }
    func stop() { removeAllAnimations() }

    func fit(width: CGFloat, in bounds: CGRect, rightToLeft: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let leading = CGRect(x: bounds.minX, y: bounds.minY, width: min(bounds.width, ceil(width)), height: bounds.height)
        frame = rightToLeft ? leading.mirrored(across: bounds) : leading
        startPoint = CGPoint(x: rightToLeft ? 1 : 0, y: 0.5)
        endPoint = CGPoint(x: rightToLeft ? 0 : 1, y: 0.5)
        CATransaction.commit()
    }
}

final class MessageBannerView: UIView {
    static let height: CGFloat = 32
    static let textFadeDuration: TimeInterval = 0.2

    private let label = UILabel.chatLabel(color: .secondaryLabel).with { $0.lineBreakMode = .byTruncatingTail }
    private let ground = UIView().with { $0.backgroundColor = UIColor.systemGray.withAlphaComponent(0.05) }
    private let topRule = UIView().with { $0.backgroundColor = .separator }
    private let bottomRule = UIView().with { $0.backgroundColor = .separator }
    private var shown: String?

    var groundBleed = UIEdgeInsets.zero { didSet { if groundBleed != oldValue { setNeedsLayout() } } }
    var textInset: CGFloat = 0 { didSet { if textInset != oldValue { setNeedsLayout() } } }
    var font: UIFont = .preferredFont(forTextStyle: .footnote) { didSet { label.font = font } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        [topRule, bottomRule].forEach(ground.addSubview)
        label.font = font
        [ground, label].forEach(addSubview)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func show(_ text: String, animated: Bool) {
        let line = text.singleLine
        guard line != shown else { return }
        let previous = shown
        shown = line
        label.layer.removeAllAnimations()
        label.text = line
        accessibilityLabel = line
        if animated, previous != nil, window != nil, !UIAccessibility.isReduceMotionEnabled {
            label.layer.add(CATransition().with {
                $0.type = .fade
                $0.duration = Self.textFadeDuration
            }, forKey: "content")
        }
    }

    func reset() {
        shown = nil
        label.layer.removeAllAnimations()
        label.text = nil
        accessibilityLabel = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rule = 1 / max(traitCollection.displayScale, 1)
        ground.frame = bounds.inset(by: UIEdgeInsets(top: 0, left: -groundBleed.left, bottom: 0, right: -groundBleed.right))
        topRule.frame = CGRect(x: 0, y: 0, width: ground.bounds.width, height: rule)
        bottomRule.frame = CGRect(x: 0, y: ground.bounds.height - rule, width: ground.bounds.width, height: rule)
        label.frame = bounds.insetBy(dx: textInset, dy: 0)
    }
}
