@testable import FlowDown
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct CapsuleProgressBarTests {
    private static func bar(height: CGFloat = 4, _ fraction: Double?) -> CapsuleProgressBar {
        CapsuleProgressBar(color: .red, track: .blue).with {
            $0.frame = CGRect(x: 0, y: 0, width: 200, height: height)
            $0.fraction = fraction
            $0.layoutIfNeeded()
        }
    }

    private static func filled(_ bar: CapsuleProgressBar) -> CGRect {
        bar.subviews[0].frame.intersection(bar.bounds)
    }

    /// Whether the points of the bar are drawn in the colour of the filled part, of the track, or not at all.
    private static func drawn(_ bar: UIView, at points: [CGPoint]) -> [String] {
        points.map { point in
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            )
            // A hundredth of a point, so that nothing around it is mixed in.
            context?.scaleBy(x: 100, y: 100)
            context?.translateBy(x: -point.x, y: -point.y)
            if let context { bar.layer.render(in: context) }
            return pixel[3] < 128 ? "nothing" : pixel[0] > pixel[2] ? "filled" : "track"
        }
    }

    @Test(arguments: [4, 6] as [CGFloat])
    func `both ends of the bar and the end of the filled part are half circles`(height: CGFloat) {
        let bar = Self.bar(height: height, 0.5)
        let edge = 0.1
        #expect(bar.layer.cornerRadius == height / 2 && bar.subviews[0].layer.cornerRadius == height / 2)
        #expect(Self.filled(bar) == CGRect(x: 0, y: 0, width: 100, height: height))
        #expect(Self.drawn(bar, at: [
            CGPoint(x: edge, y: edge), CGPoint(x: edge, y: height / 2),
            CGPoint(x: 100 - edge, y: edge), CGPoint(x: 100 - edge, y: height / 2), CGPoint(x: 100 - edge, y: height - edge),
            CGPoint(x: 200 - edge, y: edge), CGPoint(x: 200 - edge, y: height / 2),
        ]) == ["nothing", "filled", "track", "filled", "track", "nothing", "track"])
    }

    @Test
    func `a small share is a full dot, none is nothing, and all of it fills the bar to its end`() {
        #expect(Self.filled(Self.bar(0.001)) == CGRect(x: 0, y: 0, width: 4, height: 4))
        #expect(Self.filled(Self.bar(0)).width == 0)
        #expect(Self.filled(Self.bar(0.99)).width == 198)
        let full = Self.bar(1)
        #expect(Self.filled(full) == full.bounds)
        #expect(Self.drawn(full, at: [CGPoint(x: 199.9, y: 2), CGPoint(x: 199.9, y: 0.1)]) == ["filled", "nothing"])
    }

    @Test
    func `it fills from the right in a language that is read from the right`() {
        let bar = CapsuleProgressBar(color: .red, track: .blue)
        bar.semanticContentAttribute = .forceRightToLeft
        bar.frame = CGRect(x: 0, y: 0, width: 200, height: 4)
        bar.fraction = 0.25
        bar.layoutIfNeeded()
        #expect(Self.filled(bar) == CGRect(x: 150, y: 0, width: 50, height: 4))
        #expect(Self.drawn(bar, at: [CGPoint(x: 150.1, y: 0.1), CGPoint(x: 150.1, y: 2), CGPoint(x: 199.9, y: 2)]) == ["track", "filled", "filled"])
    }

    @Test
    func `it slides forward, and is there at once when a new round begins or it was hidden`() async throws {
        try await withAsyncWindow(makeKey: true) { _, controller in
            let bar = Self.bar(0.2)
            let fill = bar.subviews[0]
            var slides: Bool { fill.layer.animation(forKey: "slide") != nil }
            controller.view.addSubview(bar)
            controller.view.layoutIfNeeded()
            CATransaction.flush()
            #expect(!slides)

            bar.fraction = 0.6
            #expect(slides == !UIAccessibility.isReduceMotionEnabled)
            #expect(Self.filled(bar).width == 120)

            bar.fraction = 0.1
            #expect(!slides && Self.filled(bar).width == 20)

            // As a table does that updates its rows at once.
            UIView.performWithoutAnimation { bar.fraction = 0.3 }
            #expect(slides == !UIAccessibility.isReduceMotionEnabled)
            #expect(Self.filled(bar).width == 60)

            bar.isHidden = true
            bar.fraction = 0.8
            bar.isHidden = false
            #expect(!slides && Self.filled(bar).width == 160)

            bar.fraction = nil
            bar.fraction = 0.5
            #expect(slides == !UIAccessibility.isReduceMotionEnabled, "a size that becomes known")
        }
    }
}
