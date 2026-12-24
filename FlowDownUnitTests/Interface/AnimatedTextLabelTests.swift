@testable import FlowDown
import Foundation
import Litext
@testable import LitextAnimation
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct AnimatedTextLabelTests {
    private nonisolated static let samples = [
        "浮望", "國語書龍鬱", "ひらがな漢字ぱぴプジ", "한국어 뷁쫓", "ปู่ฎีกาน้ำผึ้งที่", "ẨẪỖỆ Ặng", "اَلْعَرَبِيَّةُ جيم", "Title 🐦👨‍👩‍👧‍👦", "翻译 iDjg", "FlowDown", "100%",
    ]
    private static let categories: [UIContentSizeCategory] = [.extraSmall, .large, .extraExtraExtraLarge, .accessibilityLarge, .accessibilityExtraExtraExtraLarge]

    private struct Ink {
        let rows: ClosedRange<Int>
        let height: Int
    }

    private static func font(_ style: UIFont.TextStyle, _ category: UIContentSizeCategory) -> UIFont {
        .preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }

    /// The fonts the label is used with, and the others the system has.
    private static let fonts: [UIFont] = categories.flatMap { [font(.title3, $0).bold, font(.body, $0)] } + [
        .systemFont(ofSize: 17, weight: .semibold), .systemFont(ofSize: 15, weight: .black), .rounded(ofSize: 19, weight: .bold), .monospacedDigitSystemFont(ofSize: 16, weight: .regular),
    ]

    private static func label(_ text: String, font: UIFont, in controller: UIViewController, width: CGFloat? = nil) throws -> (AnimatedTextLabel, LTXAnimatableLabel) {
        let label = AnimatedTextLabel()
        label.font = font
        label.text = text
        label.frame = CGRect(origin: CGPoint(x: 10, y: 200), size: label.intrinsicContentSize)
        if let width { label.frame.size.width = width }
        controller.view.addSubview(label)
        label.layoutIfNeeded()
        let inner = try #require(label.subviews.first as? LTXAnimatableLabel)
        inner.finishAnimations()
        inner.layoutIfNeeded()
        return (label, inner)
    }

    /// Draws a layer with room around it and tells which pixel rows have ink, counted from the top of the layer.
    /// On screen a layer has a bitmap of exactly its size, so rows above 0 and below its height are cut off there.
    private static func ink(of layer: CALayer, scale: CGFloat, withSublayers: Bool = false) throws -> Ink? {
        let room: CGFloat = 80
        let size = CGSize(width: (layer.bounds.width + 2 * room) * scale, height: (layer.bounds.height + 2 * room) * scale)
        let context = try #require(CGContext(
            data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        if layer.contentsAreFlipped() {
            context.translateBy(x: 0, y: CGFloat(context.height))
            context.scaleBy(x: 1, y: -1)
        }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: room - layer.bounds.minX, y: room - layer.bounds.minY)
        if withSublayers { layer.render(in: context) } else { layer.draw(in: context) }
        let data = try #require(context.data)
        let empty = [UInt8](repeating: 0, count: context.bytesPerRow)
        let inked = (0 ..< context.height).filter { memcmp(data + $0 * context.bytesPerRow, empty, context.width * 4) != 0 }
        guard let first = inked.first, let last = inked.last else { return nil }
        let top = Int((room * scale).rounded())
        return Ink(rows: first - top ... last - top, height: Int((layer.bounds.height * scale).rounded(.up)))
    }

    /// What the display link does for each frame.
    private static func showFrame(of label: LTXAnimatableLabel, at time: CFTimeInterval) throws {
        label.currentTime = time
        label.invalidation.reset(layout: label.textLayout)
        guard try #require(label.animator).advance(to: time, invalidation: label.invalidation) else { return label.finishAnimations() }
        label.updateAnimationRegion()
    }

    private static func isWhole(_ ink: Ink) -> Bool { ink.rows.lowerBound >= 0 && ink.rows.upperBound < ink.height }

    @Test(arguments: Self.samples)
    func `every stroke is inside the layer it is drawn in, in every size`(text: String) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { _, controller in
            for font in Self.fonts {
                let (label, inner) = try Self.label(text, font: font, in: controller)
                defer { label.removeFromSuperview() }
                for scale in [2, 3] as [CGFloat] {
                    let ink = try #require(try Self.ink(of: inner.layer, scale: scale))
                    #expect(Self.isWhole(ink), "\(text) in \(font.fontName) \(font.pointSize) at \(scale)x: \(ink)")
                }
            }
        }
    }

    @Test(arguments: Self.samples)
    func `text that is shortened keeps every stroke`(text: String) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { _, controller in
            for font in Self.fonts {
                let wide = try Self.label(text, font: font, in: controller).0
                wide.removeFromSuperview()
                let (label, inner) = try Self.label(text, font: font, in: controller, width: (wide.bounds.width * 0.7).rounded())
                defer { label.removeFromSuperview() }
                #expect(inner.attributedText.string.hasSuffix("…"))
                let ink = try #require(try Self.ink(of: inner.layer, scale: 3))
                #expect(Self.isWhole(ink), "\(text) in \(font.fontName) \(font.pointSize): \(ink)")
            }
        }
    }

    @Test(arguments: Self.samples, [false, true])
    func `every stroke is inside the layer while the text rolls`(text: String, countsDown: Bool) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { _, controller in
            for font in [Self.font(.title3, .large).bold, Self.font(.body, .accessibilityExtraExtraExtraLarge)] {
                for (old, new) in [("新的对话 g", text), (text, "新的对话 g"), (text, "")] {
                    let (label, inner) = try Self.label(old, font: font, in: controller)
                    defer { label.removeFromSuperview() }
                    label.countsDown = countsDown
                    var now: CFTimeInterval = 1000
                    inner.clock = { now }
                    label.text = new
                    label.frame.size = label.intrinsicContentSize
                    label.layoutIfNeeded()
                    inner.layoutIfNeeded()
                    #expect(inner.isAnimating)
                    var moments = 0
                    while inner.isAnimating, now < 1005 {
                        try Self.showFrame(of: inner, at: now)
                        guard inner.isAnimating, let layer = inner.animationLayer else { break }
                        if let ink = try Self.ink(of: layer, scale: 3) {
                            moments += 1
                            #expect(Self.isWhole(ink), "\(old) to \(new) after \(now - 1000) s, \(font.pointSize): \(ink)")
                        }
                        now += 0.06
                    }
                    #expect(moments > 5 && !inner.isAnimating)
                }
            }
        }
    }

    /// Where the letters stand, counted from the top of the label.
    private static func baseline(of label: AnimatedTextLabel, _ inner: LTXAnimatableLabel) throws -> CGFloat {
        let line = try #require(inner.layoutLines.first)
        return inner.convert(inner.viewRect(fromLayoutRect: CGRect(origin: line.baselineOrigin, size: .zero)), to: label).minY
    }

    @Test(arguments: ["FlowDown", "100%", "Ågjpq (12)"])
    func `a line in the label's own font is in the middle of the label`(text: String) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { window, controller in
            for font in Self.fonts {
                let (label, inner) = try Self.label(text, font: font, in: controller)
                defer { label.removeFromSuperview() }
                let line = try #require(inner.layoutLines.first)
                let top = inner.viewRect(fromLayoutRect: CGRect(origin: line.baselineOrigin, size: .zero)).minY
                let above = ((label.bounds.height - line.rect.height) / 2 * window.screen.scale).rounded() / window.screen.scale
                #expect(try abs(Self.baseline(of: label, inner) - above - top) < 0.01, "\(font.fontName) \(font.pointSize)")
            }
        }
    }

    @Test(arguments: ["浮望", "國語書龍鬱", "ひらがな漢字ぱぴプジ", "한국어 뷁쫓", "翻译 iDjg"])
    func `other scripts stand as high in the label as Latin letters`(text: String) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { _, controller in
            for font in Self.fonts {
                let (latin, latinInner) = try Self.label("FlowDown", font: font, in: controller)
                let (label, inner) = try Self.label(text, font: font, in: controller)
                defer { [latin, label].forEach { $0.removeFromSuperview() } }
                let expected = try Self.baseline(of: latin, latinInner) - latin.bounds.midY
                let actual = try Self.baseline(of: label, inner) - label.bounds.midY
                #expect(abs(actual - expected) < 0.51, "\(font.fontName) \(font.pointSize): \(actual), Latin \(expected)")
            }
        }
    }

    @Test(arguments: Self.samples)
    func `a picture of a page has the text where the screen has it`(text: String) throws {
        try withWindow(size: CGSize(width: 1200, height: 800), makeKey: true) { window, controller in
            let scale = window.screen.scale
            let (label, inner) = try Self.label(text, font: Self.font(.title3, .large).bold, in: controller)
            let shown = try #require(try Self.ink(of: inner.layer, scale: scale))
            let pictured = try #require(try Self.ink(of: label.layer, scale: scale, withSublayers: true))
            let top = Int((inner.frame.minY * scale).rounded())
            #expect(pictured.rows == shown.rows.lowerBound + top ... shown.rows.upperBound + top)
        }
    }
}
