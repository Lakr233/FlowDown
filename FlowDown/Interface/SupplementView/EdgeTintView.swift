//
//  EdgeTintView.swift
//  FlowDown
//
//  A layer of the page's own background colour over a soft edge, faded by
//  the same mask as the edge's frost (`ProgressiveBlurView`): a vertical
//  gradient whose alpha at each stop is `opacity * style.strength(at:edge:)`
//  where the frost's is `style.frostOpacity * style.strength(at:edge:)`.
//  Stands over the `ProgressiveBlurView` it tints, in the same frame.
//  Owner, tuned in Blur Tuner for 5.3.2 (底色蒙层).
//

import SwiftUI
import UIKit

final class EdgeTintView: UIView {
    /// As many stops as `ProgressiveBlurView` gives its frost mask.
    private static let stopCount = 16

    private(set) var opacity: Double = 0
    private(set) var style: ProgressiveBlurStyle = .standard
    private(set) var edge: VerticalEdge = .top

    private let tintMask = CAGradientLayer()
    private var drawn: (opacity: Double, style: ProgressiveBlurStyle, edge: VerticalEdge)?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .background
        layer.mask = tintMask
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    /// The alpha of the tint at `fraction` of the height (0 at the top).
    func alpha(at fraction: CGFloat) -> CGFloat {
        opacity * style.strength(at: fraction, edge: edge)
    }

    func update(opacity: Double, style: ProgressiveBlurStyle, edge: VerticalEdge = .top) {
        self.opacity = opacity
        self.style = style
        self.edge = edge
        isHidden = opacity <= 0
        if let drawn, drawn.opacity == opacity, drawn.style == style, drawn.edge == edge { return }
        drawn = (opacity, style, edge)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let locations = (0 ... Self.stopCount).map { CGFloat($0) / CGFloat(Self.stopCount) }
        tintMask.locations = locations.map { NSNumber(value: Double($0)) }
        tintMask.colors = locations.map { CGColor(gray: 0, alpha: alpha(at: $0)) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintMask.frame = bounds
        CATransaction.commit()
    }
}
