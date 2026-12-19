import Litext
import UIKit

/// The long-press preview of a message: a card of its own, drawn for the preview on a solid background, with the
/// message at its real size. A message too tall to leave room for the menu shows its top part, cut between two
/// lines, and the card closes with an ellipsis row.
enum MessageContextMenuPreview {
    static let cornerRadius: CGFloat = 12
    static let contentPadding: CGFloat = 12
    static let heightFraction: CGFloat = 0.45
    static let minimumHeight: CGFloat = 120
    /// From the bottom of the last line shown to the bottom of the card (or of a bubble cut short), the ellipsis centred in it.
    static let ellipsisRowHeight: CGFloat = 30
    /// Room kept under the last line's typographic box for glyphs that reach below it.
    static let lineOverhang: CGFloat = 2

    /// What a row shows on its card, in the row's `contentView` coordinates.
    struct Content: Equatable {
        /// The part of the row the card shows; the card adds `padding` on every side.
        var rect: CGRect
        var padding: CGFloat = 0
        var cornerRadius: CGFloat = MessageContextMenuPreview.cornerRadius
        /// The bubble the card draws behind the content, for the user's own messages.
        var bubble: CGRect?
        /// Where the text runs; the ellipsis sits at its leading edge.
        var textFrame: CGRect?
        /// Vertical spans of lines of text, which the cut never runs through.
        var lines: [ClosedRange<CGFloat>] = []
        /// Vertical spans of photos, file chips, code blocks and tables, which the cut steps over unless that would
        /// leave the card less than half full.
        var blocks: [ClosedRange<CGFloat>] = []
    }

    struct Layout: Equatable {
        /// How much of the content shows, from its top: all of it, or down to the cut.
        var shownHeight: CGFloat
        /// Whether the content is cut, so the card closes with the ellipsis row.
        var isCut: Bool
        /// The whole card, padding and ellipsis row included.
        var height: CGFloat
    }

    /// The tallest card that still leaves the menu room in a window with `availableHeight` of safe area.
    static func maximumHeight(forAvailableHeight availableHeight: CGFloat) -> CGFloat {
        max(minimumHeight, (availableHeight * heightFraction).rounded(.down))
    }

    static func layout(of content: Content, maximumHeight: CGFloat) -> Layout {
        let top = content.rect.minY
        let local = { (span: ClosedRange<CGFloat>) in (span.lowerBound - top) ... (span.upperBound - top) }
        return layout(
            contentHeight: content.rect.height, padding: content.padding,
            lines: content.lines.map(local), blocks: content.blocks.map(local),
            bubble: content.bubble.map { local($0.minY ... $0.maxY) }, maximumHeight: maximumHeight,
        )
    }

    /// Lays out a card for content `contentHeight` tall with `padding` around it. Spans are measured from the
    /// content's top. Content that fits shows whole; anything taller is cut between lines, and the ellipsis row
    /// closes the card (and a bubble cut short, inside the card's padding).
    static func layout(
        contentHeight: CGFloat, padding: CGFloat, lines: [ClosedRange<CGFloat>], blocks: [ClosedRange<CGFloat>] = [],
        bubble: ClosedRange<CGFloat>? = nil, maximumHeight: CGFloat,
    ) -> Layout {
        let whole = contentHeight + padding * 2
        guard whole > maximumHeight else { return .init(shownHeight: contentHeight, isCut: false, height: whole) }
        let bubbleClosing = bubble == nil ? 0 : padding
        let room = max(0, maximumHeight - padding - ellipsisRowHeight - bubbleClosing)
        let shown = cut(within: room, lines: lines, blocks: blocks)
        let cutsBubble = bubble.map { $0.lowerBound < shown && shown < $0.upperBound } ?? false
        return .init(shownHeight: shown, isCut: true, height: padding + shown + ellipsisRowHeight + (cutsBubble ? bubbleClosing : 0))
    }

    /// Where content cut to fit `room` ends: at or above `room`, between two lines of text and clear of blocks, right
    /// under the last line or block shown. A block too tall to step over (a big photo or code block) is cut through
    /// instead, still between its own lines of text.
    static func cut(within room: CGFloat, lines: [ClosedRange<CGFloat>], blocks: [ClosedRange<CGFloat>] = []) -> CGFloat {
        let spans = lines + blocks
        let between = point(atOrAbove: room, clearOf: spans)
        if between >= room / 2 {
            guard let end = spans.map(\.upperBound).filter({ $0 <= between }).max(), end >= room / 2 else { return between }
            return min(between, end + lineOverhang)
        }
        let throughBlock = point(atOrAbove: room, clearOf: lines)
        return throughBlock >= room / 2 ? throughBlock : room
    }

    /// The lowest point at or above `limit` that no span runs across.
    static func point(atOrAbove limit: CGFloat, clearOf spans: [ClosedRange<CGFloat>]) -> CGFloat {
        var point = limit
        while let span = spans.first(where: { $0.lowerBound < point && point < $0.upperBound }) { point = span.lowerBound }
        return point
    }

    /// Where a card `height` tall lifts from: the message's own top when that is on screen, else the top of what is
    /// visible of the message, so it never starts off screen.
    static func top(ofHeight height: CGFloat, showing span: ClosedRange<CGFloat>, visibleFrom visibleTop: CGFloat) -> CGFloat {
        min(max(span.lowerBound, visibleTop), max(span.lowerBound, span.upperBound - height))
    }
}

/// The card the long-press preview lifts. It is opaque all over, so nothing of the row behind it shows through while
/// it lifts, moves or settles back; the row's content hides under it while the menu is up.
final class MessagePreviewCardView: UIView {
    /// The message as drawn, from the top of the card down to its bottom.
    let image: UIImage
    let layout: MessageContextMenuPreview.Layout
    private(set) var ellipsisView: UIImageView?
    private var continuationView: UIView?

    /// - Parameters:
    ///   - image: the content as drawn over the card's whole area, padding included.
    ///   - bubble: where the bubble sits on the card, for the user's own messages.
    ///   - ellipsisLeading: the leading edge of the text, where the ellipsis starts.
    init(
        image: UIImage, layout: MessageContextMenuPreview.Layout, width: CGFloat, padding: CGFloat, cornerRadius: CGFloat,
        background: UIColor, bubble: CGRect?, ellipsisLeading: CGFloat, ellipsisFont: UIFont, traits: UITraitCollection,
        rightToLeft: Bool,
    ) {
        self.image = image
        self.layout = layout
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: layout.height))
        backgroundColor = background
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isUserInteractionEnabled = false

        let contentBottom = padding + layout.shownHeight
        let closing = layout.isCut ? contentBottom + MessageContextMenuPreview.ellipsisRowHeight : bounds.height
        if let bubble {
            let frame = CGRect(x: bubble.minX, y: bubble.minY, width: bubble.width, height: min(bubble.maxY, closing) - bubble.minY)
            if frame.height > 0 {
                addSubview(MessageAccentGradientView(frame: frame).with {
                    $0.layer.cornerRadius = MessageContextMenuPreview.cornerRadius
                    $0.layer.cornerCurve = .continuous
                    $0.clipsToBounds = true
                    $0.updateColors(for: traits)
                })
            }
        }

        guard layout.isCut else {
            addSubview(UIImageView(image: image).with { $0.frame = bounds })
            return
        }
        // Above the cut the message as drawn; below it the ellipsis, over the next lines kept hidden until the card
        // lands back on the row.
        addSubview(clipped(CGRect(x: 0, y: 0, width: width, height: contentBottom)))
        let continuation = clipped(CGRect(x: 0, y: contentBottom, width: width, height: bounds.height - contentBottom))
        continuation.alpha = 0
        addSubview(continuation)
        continuationView = continuation

        let symbol = UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(font: ellipsisFont, scale: .medium))
        let ellipsis = UIImageView(image: symbol?.withRenderingMode(.alwaysTemplate))
        ellipsis.tintColor = UIColor.secondaryLabel.resolvedColor(with: traits)
        ellipsis.sizeToFit()
        let size = ellipsis.bounds.size
        let x = rightToLeft ? ellipsisLeading - size.width : ellipsisLeading
        ellipsis.frame = CGRect(x: x, y: contentBottom + (MessageContextMenuPreview.ellipsisRowHeight - size.height) / 2, width: size.width, height: size.height)
        addSubview(ellipsis)
        ellipsisView = ellipsis
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    /// Whether the card ends in the ellipsis row (and not in the message's continuation).
    var showsEllipsis: Bool { (ellipsisView?.alpha ?? 0) > 0 }

    /// Trades the ellipsis for the lines under it, so the card lands on the row exactly as the row looks.
    func revealContinuation() {
        ellipsisView?.alpha = 0
        continuationView?.alpha = 1
    }

    /// The card as it looks once landed (the lines under the ellipsis showing), drawn into a still with its corners.
    func landingStill() -> UIView {
        let shown = (ellipsis: ellipsisView?.alpha, continuation: continuationView?.alpha)
        let format = UIGraphicsImageRendererFormat(for: traitCollection)
        format.opaque = false
        var drawn = UIImage()
        UIView.performWithoutAnimation {
            revealContinuation()
            drawn = UIGraphicsImageRenderer(bounds: bounds, format: format).image { layer.render(in: $0.cgContext) }
            if let alpha = shown.ellipsis { ellipsisView?.alpha = alpha }
            if let alpha = shown.continuation { continuationView?.alpha = alpha }
        }
        return UIImageView(image: drawn).with {
            $0.frame = bounds
            $0.layer.cornerRadius = layer.cornerRadius
            $0.layer.cornerCurve = layer.cornerCurve
            $0.clipsToBounds = true
            $0.isUserInteractionEnabled = false
        }
    }

    private func clipped(_ frame: CGRect) -> UIView {
        UIView(frame: frame).with {
            $0.clipsToBounds = true
            $0.addSubview(UIImageView(image: image).with { $0.frame = CGRect(x: -frame.minX, y: -frame.minY, width: bounds.width, height: bounds.height) })
        }
    }
}

extension TextLabelView {
    /// The vertical span of each laid-out line, in `view`'s coordinates.
    func lineSpans(in view: UIView) -> [ClosedRange<CGFloat>] {
        layoutLines.map { line in
            let rect = convert(viewRect(fromLayoutRect: line.rect), to: view)
            return rect.minY ... rect.maxY
        }
    }
}
