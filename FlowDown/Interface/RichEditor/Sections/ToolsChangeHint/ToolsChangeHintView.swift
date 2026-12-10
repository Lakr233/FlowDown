import UIKit

private func makeHintLabel() -> UILabel {
    let label = UILabel()
    label.font = .preferredFont(forTextStyle: .footnote)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .secondaryLabel
    return label
}

final class ToolsChangeHintView: UIView {
    static let gapAboveInput: CGFloat = 8

    let label = makeHintLabel()
    private let capsule = UIView()
    private let fillView = UIView()
    private var glassView: UIVisualEffectView?
    private let horizontalPadding: CGFloat = 12
    private let verticalPadding: CGFloat = 6
    private(set) var isActive = false

    var fillColor: UIColor = .background { didSet { fillView.backgroundColor = fillColor } }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        capsule.isUserInteractionEnabled = false
        capsule.alpha = 0
        capsule.isHidden = true
        addSubview(capsule)

        fillView.backgroundColor = fillColor
        #if !targetEnvironment(macCatalyst)
            if #available(iOS 26, *) {
                glassView = UIVisualEffectView(effect: UIGlassEffect())
                glassView?.isUserInteractionEnabled = false
            }
        #endif
        for layerView in [fillView, glassView].compactMap(\.self) {
            layerView.layer.cornerCurve = .continuous
            layerView.clipsToBounds = true
            capsule.addSubview(layerView)
        }
        if glassView == nil {
            fillView.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
            fillView.layer.borderColor = UIColor.label.withAlphaComponent(0.1).cgColor
        }
        label.textAlignment = .center
        capsule.addSubview(label)

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            if self.glassView == nil { self.fillView.layer.borderColor = UIColor.label.withAlphaComponent(0.1).cgColor }
            self.superview?.setNeedsLayout()
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func preferredSize(maxWidth: CGFloat) -> CGSize {
        let textWidth = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).width
        return CGSize(width: min(max(0, maxWidth), ceil(textWidth) + horizontalPadding * 2), height: ceil(label.font.lineHeight) + verticalPadding * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        capsule.bounds = bounds
        capsule.center = CGPoint(x: bounds.midX, y: bounds.midY)
        for layerView in [fillView, glassView].compactMap(\.self) {
            layerView.frame = capsule.bounds
            layerView.layer.cornerRadius = bounds.height / 2
        }
        label.frame = capsule.bounds.insetBy(dx: horizontalPadding, dy: verticalPadding)
    }

    @discardableResult
    func setActive(_ active: Bool, text: String) -> Bool {
        if active || !text.isEmpty { label.text = text }
        guard active != isActive else {
            if active { superview?.setNeedsLayout() }
            return false
        }
        isActive = active
        superview?.setNeedsLayout()
        animateCapsule(visible: active)
        return active
    }

    private func animateCapsule(visible: Bool) {
        if visible {
            superview?.layoutIfNeeded()
            capsule.isHidden = false
        }
        guard window != nil else {
            capsule.transform = .identity
            capsule.alpha = visible ? 1 : 0
            capsule.isHidden = !visible
            return
        }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if visible { capsule.transform = reduceMotion ? .identity : CGAffineTransform(translationX: 0, y: 8) }
        UIView.animate(
            withDuration: visible ? 0.3 : 0.2, delay: 0,
            options: [visible ? .curveEaseOut : .curveEaseIn, .beginFromCurrentState, .allowUserInteraction],
        ) {
            self.capsule.alpha = visible ? 1 : 0
            self.capsule.transform = (visible || reduceMotion) ? .identity : CGAffineTransform(translationX: 0, y: 4)
        } completion: { _ in
            guard !visible, !self.isActive else { return }
            self.capsule.isHidden = true
            self.capsule.transform = .identity
        }
    }
}

final class VisualInputHintBar: EditorSectionView {
    let label = makeHintLabel()
    private let leadingInset: CGFloat = 8
    private let verticalPadding: CGFloat = 2
    private(set) var isActive = false

    override func initializeViews() {
        super.initializeViews()
        label.numberOfLines = 0
        addSubview(label)
        alpha = 0
        isHidden = true
        heightPublisher.send(0)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.publishHeight() }
    }

    @discardableResult
    func setActive(_ active: Bool, text: String) -> Bool {
        label.text = text
        guard active != isActive else {
            if active { publishHeight() }
            return false
        }
        isActive = active
        isHidden = !active
        doWithAnimation { self.alpha = active ? 1 : 0 }
        publishHeight()
        return active
    }

    private func publishHeight() {
        guard isActive else {
            heightPublisher.send(0)
            return
        }
        let width = max(0, bounds.width - leadingInset * 2)
        let size = label.sizeThatFits(CGSize(width: width > 0 ? width : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        heightPublisher.send(ceil(size.height) + verticalPadding * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard isActive else { return }
        label.frame = CGRect(x: leadingInset, y: verticalPadding, width: max(0, bounds.width - leadingInset * 2), height: max(0, bounds.height - verticalPadding * 2))
        publishHeight()
    }
}
