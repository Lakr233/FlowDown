import SwiftUI
import UIKit

private func withoutLayerActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    body()
}

// Uses runtime CABackdropLayer / CAFilter lookups and degrades to no-op if absent.
struct ProgressiveBlurStyle: Equatable {
    enum Curve: Equatable { case smootherstep, linear }

    var radius: CGFloat = 1.1
    var hold: CGFloat = 0.1
    var frostRadius: CGFloat = 16
    var frostOpacity: Double = 0.2
    var curve: Curve = .smootherstep

    static let standard = Self()
    private static let stopCount = 16

    func strength(at fraction: CGFloat, edge: VerticalEdge) -> CGFloat {
        let fromFar = edge == .top ? 1 - fraction : fraction
        let t = min(max(fromFar / max(1 - hold, 0.01), 0), 1)
        return curve == .linear ? t : t * t * t * (t * (6 * t - 15) + 10)
    }

    func mask(edge: VerticalEdge, height: CGFloat) -> CGImage? {
        let rows = max(2, Int(height.rounded(.up)))
        guard let context = CGContext(
            data: nil, width: 1, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return nil }
        for row in 0 ..< rows {
            context.setFillColor(gray: 0, alpha: strength(at: CGFloat(rows - 1 - row) / CGFloat(rows - 1), edge: edge))
            context.fill(CGRect(x: 0, y: row, width: 1, height: 1))
        }
        return context.makeImage()
    }

    func applyGradientMask(to layer: CAGradientLayer, opacity: Double, edge: VerticalEdge) {
        let locations = (0 ... Self.stopCount).map { CGFloat($0) / CGFloat(Self.stopCount) }
        layer.locations = locations.map { NSNumber(value: Double($0)) }
        layer.colors = locations.map { CGColor(gray: 0, alpha: opacity * strength(at: $0, edge: edge)) }
    }
}

final class ProgressiveBlurView: UIView {
    var edge: VerticalEdge = .top { didSet { setNeedsLayout() } }
    var style: ProgressiveBlurStyle = .standard { didSet { setNeedsLayout() } }

    private static let frostMatrix: [Float] = [
        0.8688, 0.1191, 0.0121, 0, 0,
        0.0354, 0.9525, 0.0120, 0, 0,
        0.0354, 0.1192, 0.8454, 0, 0,
        0, 0, 0, 1, 0,
    ]

    private let content = (NSClassFromString("CABackdropLayer") as? CALayer.Type)?.init()
    private let frost = (NSClassFromString("CABackdropLayer") as? CALayer.Type)?.init()
    private let frostMask = CAGradientLayer()
    private var drawn: (edge: VerticalEdge, height: CGFloat, style: ProgressiveBlurStyle)?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        frost?.mask = frostMask
        if let content { layer.addSublayer(content) }
        if let frost { layer.addSublayer(frost) }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func layoutAsBarEdge(_ frame: CGRect) {
        self.frame = frame
        let target = FloatingChrome.edgeStyle(height: frame.height)
        if style != target { style = target }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let content, let frost else { return }
        withoutLayerActions {
            let scale = traitCollection.displayScale
            for backdrop in [content, frost] {
                backdrop.setValue(scale, forKey: "scale")
                backdrop.frame = bounds
            }
            frostMask.frame = bounds

            let height = bounds.height
            guard height > 0,
                  drawn.map({ $0.edge != edge || $0.height != height || $0.style != style }) ?? true,
                  let mask = style.mask(edge: edge, height: height)
            else { return }
            drawn = (edge, height, style)

            content.filters = [Self.filter("variableBlur", [
                "inputRadius": style.radius, "inputMaskImage": mask, "inputNormalizeEdges": true,
            ])].compactMap(\.self)
            frost.isHidden = style.frostOpacity <= 0
            let matrix = Self.frostMatrix.withUnsafeBytes {
                NSValue(bytes: $0.baseAddress!, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
            }
            frost.filters = [
                Self.filter("gaussianBlur", ["inputRadius": style.frostRadius, "inputNormalizeEdges": true, "inputDither": true]),
                Self.filter("colorMatrix", ["inputColorMatrix": matrix]),
            ].compactMap(\.self)
            style.applyGradientMask(to: frostMask, opacity: style.frostOpacity, edge: edge)
        }
    }

    private static func filter(_ type: String, _ values: [String: Any]) -> NSObject? {
        guard let filterType = NSClassFromString("CAFilter") as? NSObject.Type,
              let filter = filterType.perform(NSSelectorFromString("filterWithType:"), with: type)?
              .takeUnretainedValue() as? NSObject
        else { return nil }
        for (key, value) in values { filter.setValue(value, forKey: key) }
        return filter
    }
}

final class EdgeTintView: UIView {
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

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func alpha(at fraction: CGFloat) -> CGFloat { opacity * style.strength(at: fraction, edge: edge) }

    func update(opacity: Double, style: ProgressiveBlurStyle, edge: VerticalEdge = .top) {
        self.opacity = opacity
        self.style = style
        self.edge = edge
        isHidden = opacity <= 0
        if let drawn, drawn.opacity == opacity, drawn.style == style, drawn.edge == edge { return }
        drawn = (opacity, style, edge)
        withoutLayerActions { style.applyGradientMask(to: tintMask, opacity: opacity, edge: edge) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        withoutLayerActions { tintMask.frame = bounds }
    }
}
