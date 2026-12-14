import UIKit

/// Sizing for the long-press preview of a message: it lifts at its real size, and a message too tall to leave
/// room for the menu shows only its top part, fading out at the bottom.
enum MessageContextMenuPreview {
    static let cornerRadius: CGFloat = 12
    static let contentPadding: CGFloat = 12
    static let heightFraction: CGFloat = 0.45
    static let minimumHeight: CGFloat = 120
    static let maximumFadeHeight: CGFloat = 64

    /// What a row lifts, in its `contentView` coordinates; `padding` widens the backing around content without a bubble.
    struct Shape: Equatable {
        var rect: CGRect
        var cornerRadius: CGFloat
        var padding: CGFloat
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
