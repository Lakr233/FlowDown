import LitextAnimation
import UIKit

final class ActivitySummaryView: MessageListRowView {
    static let bannerSpacing: CGFloat = 8
    var onOpenTrace: (() -> Void)?

    private let header = ThinkingStatusLabel()
    private let bannerView = MessageBannerView().with {
        $0.isHidden = true
        $0.textInset = MessageListView.rowHorizontalPadding
    }
    private var pieces: [ActivityStepText.Piece] = []
    private var pieceLabels: [String: UIView] = [:]
    private var spareThoughtLabels: [LTXAnimatableLabel] = []
    private var spareCallLabels: [UILabel] = []
    private var stepFont: UIFont?
    private var unplacedPieces: Set<String> = []
    private var animatesStepLayout = false
    private var stepLayout: (top: CGFloat, width: CGFloat, font: UIFont)?
    private var shownID: String?

    override func setup() {
        [header, bannerView].forEach(contentView.addSubview)
        contentView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openTrace)))
        header.onShownTextChange = { [weak self] in self?.setNeedsLayout() }
    }

    func show(_ summary: MessageListView.ActivitySummary) {
        let isSameSummary = shownID == summary.id
        shownID = summary.id
        let title = summary.title
        header.animationIdentity = summary.id
        header.text = title
        header.isAccessibilityElement = true
        header.accessibilityLabel = title
        header.accessibilityTraits = .button
        let traceAction = summary.hasThoughts ? String(localized: "View Thoughts") : String(localized: "Trace")
        header.accessibilityCustomActions = [UIAccessibilityCustomAction(name: traceAction) { [weak self] _ in
            self?.onOpenTrace?()
            return true
        }]
        if let banner = summary.banner {
            bannerView.show(banner, animated: isSameSummary)
            bannerView.isHidden = false
        } else {
            bannerView.reset()
            bannerView.isHidden = true
        }
        header.isThinking = summary.isRunning
        showSteps(summary.inlineSteps, animated: Self.animatesSteps(
            isSameSummary: isSameSummary, isInWindow: window != nil, reduceMotion: UIAccessibility.isReduceMotionEnabled,
        ))
        setNeedsLayout()
    }

    static func animatesSteps(isSameSummary: Bool, isInWindow: Bool, reduceMotion: Bool) -> Bool {
        isSameSummary && isInWindow && !reduceMotion
    }

    private func showSteps(_ steps: [MessageListView.ActivitySummary.InlineStep], animated: Bool) {
        let listed = ActivityStepText.pieces(of: steps)
        let change = ActivityStepText.Change(from: pieces, to: listed)
        let font = theme.fonts.footnote
        pieces = listed
        stepFont = font
        stepLayout = nil
        animatesStepLayout = animated
        var labels: [String: UIView] = [:]
        for piece in listed {
            if let label = pieceLabels.removeValue(forKey: piece.key) {
                fill(label, with: piece, font: font, animated: animated)
                labels[piece.key] = label
                continue
            }
            let label = takeLabel(for: piece)
            let streams = animated && change.continued.contains(piece.key)
            fill(label, with: piece, font: font, animated: streams)
            label.isHidden = false
            fade(label, animated: animated && !streams)
            unplacedPieces.insert(piece.key)
            labels[piece.key] = label
        }
        for (key, label) in pieceLabels {
            unplacedPieces.remove(key)
            retire(label, animated: animated)
        }
        pieceLabels = labels
    }

    private func takeLabel(for piece: ActivityStepText.Piece) -> UIView {
        guard piece.wraps else {
            return spareCallLabels.popLast() ?? UILabel().with {
                $0.isHidden = true
                contentView.addSubview($0)
            }
        }
        let label = spareThoughtLabels.popLast() ?? ActivityStepText.makeThoughtLabel().with {
            $0.isHidden = true
            contentView.addSubview($0)
        }
        label.animationIdentity = piece.key
        label.setAttributedText(NSAttributedString(), animated: false)
        return label
    }

    private func fill(_ label: UIView, with piece: ActivityStepText.Piece, font: UIFont, animated: Bool) {
        if let label = label as? LTXAnimatableLabel {
            label.setAttributedText(ActivityStepText.thoughtText(piece.text, font: font), animated: animated)
            label.accessibilityLabel = piece.text
        } else if let label = label as? UILabel {
            ActivityStepText.configure(label, wraps: false, font: font)
            if label.text != piece.text { label.text = piece.text }
        }
    }

    private func retire(_ label: UIView, animated: Bool) {
        label.isHidden = true
        fade(label, animated: animated)
        if let label = label as? LTXAnimatableLabel {
            label.setAttributedText(NSAttributedString(), animated: false)
            label.accessibilityLabel = nil
            spareThoughtLabels.append(label)
        } else if let label = label as? UILabel {
            label.text = nil
            spareCallLabels.append(label)
        }
    }

    private func fade(_ label: UIView, animated: Bool) {
        guard animated else {
            label.layer.removeAnimation(forKey: kCATransition)
            return
        }
        label.layer.add(CATransition().with {
            $0.type = .fade
            $0.duration = MessageBannerView.textFadeDuration
        }, forKey: kCATransition)
    }

    override func themeDidUpdate() {
        header.font = theme.fonts.body
        let font = theme.fonts.footnote
        guard let stepFont, stepFont != font else { return }
        self.stepFont = font
        for piece in pieces {
            if let label = pieceLabels[piece.key] { fill(label, with: piece, font: font, animated: false) }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        header.isThinking = false
        header.reset()
        header.accessibilityCustomActions = nil
        bannerView.reset()
        bannerView.isHidden = true
        showSteps([], animated: false)
        onOpenTrace = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let scale = max(traitCollection.displayScale, 1)
        let height = Self.headerHeight(font: theme.fonts.body)
        header.frame = CGRect(x: 0, y: 0, width: (bounds.width * scale).rounded() / scale, height: (height * scale).rounded() / scale)
        if !bannerView.isHidden {
            let padding = MessageListView.rowHorizontalPadding
            let frame = CGRect(x: -padding, y: header.frame.maxY + Self.bannerSpacing, width: bounds.width + padding * 2, height: MessageBannerView.height)
            bannerView.frame = frame
            let rowFrame = convert(frame, from: contentView)
            bannerView.groundBleed = UIEdgeInsets(top: 0, left: max(0, rowFrame.minX), bottom: 0, right: max(0, self.bounds.width - rowFrame.maxX))
        }
        layoutSteps(width: bounds.width, below: header.frame.maxY)
    }

    private func layoutSteps(width: CGFloat, below top: CGFloat) {
        let font = theme.fonts.footnote
        if let stepLayout, stepLayout.top == top, stepLayout.width == width, stepLayout.font == font { return }
        stepLayout = (top, width, font)
        let animated = animatesStepLayout
        animatesStepLayout = false
        var moves: [(label: UIView, frame: CGRect)] = []
        var y = top
        var stepID: String?
        for piece in pieces {
            if piece.stepID != stepID {
                stepID = piece.stepID
                y += Self.bannerSpacing
            }
            let height = ActivityStepText.height(of: piece.text, wraps: piece.wraps, font: font, width: width)
            let drop = piece.wraps ? ActivityStepText.thoughtSetting(for: font).drop : 0
            let frame = CGRect(x: 0, y: y + drop, width: width, height: height)
            y += height
            guard let label = pieceLabels[piece.key] else { continue }
            let slides = animated && !unplacedPieces.contains(piece.key) && label.frame.origin != frame.origin
            UIView.performWithoutAnimation { label.frame = slides ? CGRect(origin: label.frame.origin, size: frame.size) : frame }
            if slides { moves.append((label, frame)) }
        }
        unplacedPieces.removeAll()
        if !moves.isEmpty { withAnimation { moves.forEach { $0.label.frame = $0.frame } } }
    }

    static func headerHeight(font: UIFont) -> CGFloat { ceil(font.lineHeight) }
    static func height(for summary: MessageListView.ActivitySummary, font: UIFont, stepFont: UIFont, width: CGFloat) -> CGFloat {
        var height = headerHeight(font: font) + (summary.banner != nil ? bannerSpacing + MessageBannerView.height : 0)
        for step in summary.inlineSteps { height += bannerSpacing + ActivityStepText.height(of: step, font: stepFont, width: width) }
        return height
    }
    @objc private func openTrace() { onOpenTrace?() }
}
