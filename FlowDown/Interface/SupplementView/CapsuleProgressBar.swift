import UIKit

/// A progress bar with round ends, also where the filled part stops. While the size of the work is not known, a light
/// runs along the bar instead of a share being filled.
final class CapsuleProgressBar: UIView {
    /// The share that is done, nil while the size is not known.
    var fraction: Double? {
        didSet {
            guard fraction != oldValue else { return }
            updateLight()
            // Forward it slides. A new round begins lower and is there at once.
            let slides = fraction ?? 0 > oldValue ?? 0 && window != nil && !isHidden && !UIAccessibility.isReduceMotionEnabled
            let start = oldValue == nil ? frame(filledTo: 0) : (fill.layer.presentation() ?? fill.layer).frame
            fill.layer.removeAnimation(forKey: "slide")
            UIView.performWithoutAnimation { fill.frame = fillFrame }
            // Not with `UIView.animate`: a table that updates its rows without animation would switch that off.
            guard slides else { return }
            fill.layer.add(CABasicAnimation(keyPath: "position").with {
                $0.fromValue = CGPoint(x: start.midX, y: start.midY)
                $0.duration = 0.25
                $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
            }, forKey: "slide")
        }
    }

    /// Longer than the bar and moved along it, which cuts it off: its end stays round, however little is done.
    private let fill = UIView()
    private let light = ShimmerLayer().with { $0.colors = [UIColor.clear, .white, .clear].map(\.cgColor) }

    init(color: UIColor, track: UIColor = .tertiarySystemFill) {
        super.init(frame: .zero)
        backgroundColor = track
        clipsToBounds = true
        fill.backgroundColor = color
        addSubview(fill)
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        NotificationCenter.default.addObserver(self, selector: #selector(updateLight), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        updateLight()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLight()
    }

    @objc private func updateLight() {
        light.stop()
        if fraction == nil, window != nil, !UIAccessibility.isReduceMotionEnabled { light.start() }
        fill.layer.mask = fraction == nil ? light : nil
        accessibilityValue = fraction?.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)) ?? String(localized: "Loading...")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        fill.layer.cornerRadius = bounds.height / 2
        fill.frame = fillFrame
        light.fit(width: fill.bounds.width, in: fill.bounds, rightToLeft: laysOutRightToLeft)
    }

    private var fillFrame: CGRect { frame(filledTo: fraction ?? 1) }

    private func frame(filledTo fraction: Double) -> CGRect {
        let end = switch fraction {
        case ...0: CGFloat.zero
        // At least a full dot.
        case ..<1: max(bounds.width * fraction, bounds.height)
        default: bounds.width + bounds.height
        }
        let width = bounds.width + 2 * bounds.height
        return directionalFrame(CGRect(x: end - width, y: 0, width: width, height: bounds.height))
    }
}
