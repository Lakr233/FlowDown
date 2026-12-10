import SnapKit
import UIKit

enum FloatingChrome {
    static let tail: CGFloat = 28
    static let buttonSize: CGFloat = 44
    static let iconConfiguration = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
    static let edgeInset: CGFloat = 16
    static let buttonSpacing: CGFloat = 8
    static let topEdgeTail: CGFloat = 64
    static let topEdgeHoldAboveButtonTop: CGFloat = 38
    static let topEdgeTintOpacity: Double = 0.8
    static let pageTail: CGFloat = 16
    static let homeIndicatorZone: CGFloat = 13
    static let homeIndicatorClearance: CGFloat = 8
    // System soft scroll edges draw an opaque hairline bar on iOS 26/27, so keep ours everywhere.
    static let usesSystemScrollEdge = false

    #if DEBUG
        static let forcesLegacyButtons = ProcessInfo.processInfo.environment["FD_FORCE_LEGACY_CHROME"] == "1"
    #else
        static let forcesLegacyButtons = false
    #endif

    static var usesSystemGlass: Bool {
        #if targetEnvironment(macCatalyst)
            return false
        #else
            if !forcesLegacyButtons, #available(iOS 26, *) { return true }
            return false
        #endif
    }

    static func topEdgeHeight(buttonBottom: CGFloat) -> CGFloat { max(0, buttonBottom) + topEdgeTail }
    static func pageEdgeHeight(controlBottom: CGFloat) -> CGFloat { max(0, controlBottom) + pageTail }

    static func topEdgeStyle(height: CGFloat, buttonTop: CGFloat) -> ProgressiveBlurStyle {
        let holdTo = max(0, buttonTop - topEdgeHoldAboveButtonTop)
        return ProgressiveBlurStyle(radius: 2, hold: height > 0 ? min(max(holdTo / height, 0), 1) : 0, frostRadius: 2, frostOpacity: 1, curve: .linear)
    }

    static func edgeStyle(height _: CGFloat) -> ProgressiveBlurStyle {
        ProgressiveBlurStyle(radius: 2, hold: 0, frostRadius: 16, frostOpacity: 0.6, curve: .linear)
    }

    static var fullFadeEdgeStyle: ProgressiveBlurStyle { edgeStyle(height: 0) }

    static func bottomRowInset(safeAreaBottom: CGFloat, margin: CGFloat, raisedBy: CGFloat = 0) -> CGFloat {
        safeAreaBottom > 0 ? max(homeIndicatorZone + homeIndicatorClearance - max(0, raisedBy), margin) : margin
    }

    static func bottomRowInset(of view: UIView, margin: CGFloat) -> CGFloat {
        let raisedBy = view.window.map { $0.bounds.maxY - view.convert(view.bounds, to: $0).maxY } ?? 0
        return bottomRowInset(safeAreaBottom: view.safeAreaInsets.bottom, margin: margin, raisedBy: raisedBy)
    }

    static func configureTopEdge(of scrollView: UIScrollView) {
        #if !targetEnvironment(macCatalyst)
            if #available(iOS 26, *) { scrollView.topEdgeEffect.isHidden = true }
        #endif
    }

    static func hideSystemBottomEdge(of scrollView: UIScrollView) {
        #if !targetEnvironment(macCatalyst)
            if #available(iOS 26, *) { scrollView.bottomEdgeEffect.isHidden = true }
        #endif
    }
}

extension UIView {
    func wrappedInFloatingButtonSurface() -> UIView {
        let (container, content): (UIView, UIView) = {
            #if !targetEnvironment(macCatalyst)
                if FloatingChrome.usesSystemGlass, #available(iOS 26, *) {
                    let effect = UIGlassEffect()
                    effect.isInteractive = true
                    let glass = UIVisualEffectView(effect: effect)
                    glass.clipsToBounds = true
                    glass.cornerConfiguration = .capsule()
                    return (glass, glass.contentView)
                }
            #endif
            let surface = FloatingButtonSurfaceView()
            return (surface, surface.contentView)
        }()
        content.addSubview(self)
        snp.makeConstraints { $0.edges.equalToSuperview() }
        return container
    }
}

final class FloatingButtonSurfaceView: UIView, UIGestureRecognizerDelegate {
    let contentView = UIView()
    private let materialView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))

    init() {
        super.init(frame: .zero)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 3)
        layer.shadowRadius = 10
        materialView.clipsToBounds = true
        materialView.layer.cornerCurve = .continuous
        materialView.layer.borderWidth = 0.5
        addSubview(materialView)
        materialView.contentView.addSubview(contentView)

        let press = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0
        press.cancelsTouchesInView = false
        press.delegate = self
        addGestureRecognizer(press)

        updateAppearance()
        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _) in view.updateAppearance() }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        materialView.frame = bounds
        contentView.frame = materialView.contentView.bounds
        let radius = min(bounds.width, bounds.height) / 2
        materialView.layer.cornerRadius = radius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }

    private func updateAppearance() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        materialView.layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.08)).cgColor
        layer.shadowOpacity = isDark ? 0.3 : 0.1
    }

    @objc private func handlePress(_ recognizer: UILongPressGestureRecognizer) {
        let pressed = switch recognizer.state {
        case .began: true
        case .changed: bounds.insetBy(dx: -16, dy: -16).contains(recognizer.location(in: self))
        default: false
        }
        let target: CGAffineTransform = pressed ? .init(scaleX: 0.92, y: 0.92) : .identity
        guard transform != target else { return }
        UIView.animate(springDuration: 0.25, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { self.transform = target }
    }

    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
}

final class FloatingIconButton: UIButton {
    var easyHitInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)

    convenience init(systemName: String) {
        self.init(image: UIImage(systemName: systemName, withConfiguration: FloatingChrome.iconConfiguration))
    }

    init(image: UIImage?) {
        super.init(frame: .zero)
        var config = UIButton.Configuration.plain()
        config.image = image
        config.baseForegroundColor = .label
        config.contentInsets = .zero
        configuration = config
        tintColor = .label
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: FloatingChrome.buttonSize, height: FloatingChrome.buttonSize) }
    override func point(inside point: CGPoint, with _: UIEvent?) -> Bool { bounds.inset(by: easyHitInsets).contains(point) }
}
