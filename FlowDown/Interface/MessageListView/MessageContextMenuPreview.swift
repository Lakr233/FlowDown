import UIKit

/// Sizing for the long-press preview of a message: it lifts at its real size, and a message too tall to leave
/// room for the menu shows only its top part, fading out at the bottom.
enum MessageContextMenuPreview {
    static let cornerRadius: CGFloat = 12
    static let contentPadding: CGFloat = 12
    static let heightFraction: CGFloat = 0.45
    static let minimumHeight: CGFloat = 120
    static let maximumFadeHeight: CGFloat = 64

    /// One separately drawn part of a message, such as a photo, a file chip or the bubble.
    struct Piece: Equatable {
        var rect: CGRect
        var cornerRadius: CGFloat
    }

    /// What a row lifts, in its `contentView` coordinates; `padding` widens the backing around content without a bubble.
    /// With `pieces`, only those parts lift, each in its own outline, and nothing between or beside them.
    struct Shape: Equatable {
        var rect: CGRect
        var cornerRadius: CGFloat
        var padding: CGFloat
        var pieces: [Piece] = []
    }

    /// The tallest preview that still leaves the menu room in a window with `availableHeight` of safe area.
    static func maximumHeight(forAvailableHeight availableHeight: CGFloat) -> CGFloat {
        max(minimumHeight, (availableHeight * heightFraction).rounded(.down))
    }

    /// How much of `height` the preview shows, and how tall the band fading out its bottom is (zero when it all fits).
    static func shownHeight(for height: CGFloat, maximumHeight: CGFloat) -> (height: CGFloat, fadeHeight: CGFloat) {
        guard height > maximumHeight else { return (height, 0) }
        return (maximumHeight, min(maximumFadeHeight, (maximumHeight * 0.35).rounded()))
    }

    /// Where a preview `height` tall lifts from: the message's own top when that is on screen, else the top of
    /// what is visible of the message, so it never starts off screen.
    static func top(ofHeight height: CGFloat, showing span: ClosedRange<CGFloat>, visibleFrom visibleTop: CGFloat) -> CGFloat {
        min(max(span.lowerBound, visibleTop), max(span.lowerBound, span.upperBound - height))
    }

    /// The pieces' rounded outlines moved by `-origin` and cut to `bounds`, as one path.
    @MainActor
    static func outline(of pieces: [Piece], from origin: CGPoint, within bounds: CGRect) -> UIBezierPath {
        let path = UIBezierPath()
        for piece in pieces {
            let rect = piece.rect.offsetBy(dx: -origin.x, dy: -origin.y).intersection(bounds)
            guard !rect.isNull, rect.width > 0, rect.height > 0 else { continue }
            // Close each outline itself; left open, the pieces read as one contour joined across the gap.
            let outline = UIBezierPath(roundedRect: rect, cornerRadius: piece.cornerRadius)
            outline.close()
            path.append(outline)
        }
        return path
    }

    @MainActor
    static func fadeMask(size: CGSize, fadeHeight: CGFloat) -> CALayer {
        let mask = CAGradientLayer()
        mask.frame = CGRect(origin: .zero, size: size)
        let start = max(0, size.height - fadeHeight) / max(size.height, 1)
        // Ease the alpha out so the cut reads as a fade rather than a hard band.
        let steps = 6
        mask.colors = (0 ... steps).map { step in
            let t = CGFloat(step) / CGFloat(steps)
            return UIColor.black.withAlphaComponent(1 - t * t * (3 - 2 * t)).cgColor
        }
        mask.locations = (0 ... steps).map { NSNumber(value: Double(start + (1 - start) * CGFloat($0) / CGFloat(steps))) }
        return mask
    }
}
