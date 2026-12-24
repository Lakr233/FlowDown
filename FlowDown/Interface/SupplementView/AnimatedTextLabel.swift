import CoreText
import Litext
import LitextAnimation
import UIKit

/// A one-line label whose text changes roll glyph by glyph (Litext's numeric transition).
/// It sizes itself like a single-line label, truncates the tail to fit its width and centers the line vertically.
class AnimatedTextLabel: UIView {
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            animatesNextUpdate = true
            setNeedsTextUpdate()
        }
    }
    var font: UIFont = .systemFont(ofSize: UIFont.labelFontSize) { didSet { if font != oldValue { setNeedsTextUpdate() } } }
    var textColor: UIColor = .label { didSet { if textColor != oldValue { setNeedsTextUpdate() } } }
    var textAlignment: NSTextAlignment = .natural { didSet { if textAlignment != oldValue { setNeedsTextUpdate() } } }
    /// Rolls new text in from above instead of from below.
    var countsDown = false { didSet { if countsDown != oldValue { label.animator = Self.animator(countsDown: countsDown) } } }

    private let label = LTXAnimatableLabel(frame: .zero)
    private var naturalSize: CGSize = .zero
    private var lineHeight: CGFloat = 0
    private var animatesNextUpdate = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.animator = Self.animator(countsDown: countsDown)
        // LTXNumericTransitionAnimator.policy without its UIView.areAnimationsEnabled check, so a visible label still
        // animates its text inside performWithoutAnimation (the evaluation header updates there).
        label.animationPolicy = LTXClosureAnimationPolicy { $0.isInWindow && !$0.isIdentityChange }
        label.isUserInteractionEnabled = false
        isUserInteractionEnabled = false
        addSubview(label)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: ceil(naturalSize.width), height: naturalSize.height) }
    override func sizeThatFits(_: CGSize) -> CGSize { intrinsicContentSize }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    // New text is shown on layout, once the label has the final width to truncate to.
    override func layoutSubviews() {
        super.layoutSubviews()
        // Litext draws the line at zero of its bounds; the measured height is rounded up, so center the line itself.
        let scale = max(window?.screen.scale ?? traitCollection.displayScale, 1)
        let top = ((bounds.height - lineHeight) / 2 * scale).rounded() / scale
        // A layer cuts off what is drawn outside of it, and accents, emoji and other scripts reach beyond the line.
        let room = ceil(lineHeight / 2)
        label.bounds.origin.y = -room
        label.frame = CGRect(x: 0, y: top - room, width: bounds.width, height: ceil(lineHeight * scale) / scale + 2 * room)
        // Text set before the label is on screen waits for the window and then animates in.
        guard window != nil else { return }
        let shown = fittedText(width: bounds.width)
        if !shown.isEqual(to: label.attributedText) { label.setAttributedText(shown, animated: animatesNextUpdate) }
        animatesNextUpdate = false
    }

    private func setNeedsTextUpdate() {
        naturalSize = size(of: text ?? "")
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(CTLineCreateWithAttributedString(measured(text ?? "")), &ascent, &descent, nil)
        // CoreText sets the line with the metrics of `font` too, even if another font draws every character.
        lineHeight = max(ascent, font.ascender) + max(descent, -font.descender)
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func attributed(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: NSMutableParagraphStyle().with { $0.alignment = textAlignment },
        ])
    }

    private func measured(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: font])
    }

    /// Tail truncation: the words that fit on the first line followed by an ellipsis,
    /// dropping characters from the end only when that is still too wide.
    private func fittedText(width: CGFloat) -> NSAttributedString {
        let text = text ?? ""
        guard width > 0, naturalSize.width > width else { return attributed(text) }
        let framesetter = CTFramesetterCreateWithAttributedString(measured(text))
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 1_000_000), transform: nil)
        let lines = CTFrameGetLines(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil)) as? [CTLine] ?? []
        let firstLineLength = lines.first.map { CTLineGetStringRange($0).length } ?? 0
        let characters = Array((text as NSString).substring(to: firstLineLength))
        var low = 0
        var high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if size(of: String(characters[..<mid]) + "…").width <= width {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return attributed(String(characters[..<low]) + "…")
    }

    private func size(of string: String) -> CGSize {
        let framesetter = CTFramesetterCreateWithAttributedString(measured(string))
        let unlimited = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, unlimited, nil)
    }

    private static func animator(countsDown: Bool) -> LTXNumericTransitionAnimator {
        LTXNumericTransitionAnimator(configuration: .init(direction: countsDown ? .down : .up))
    }
}
