import LitextAnimation
import UIKit

@MainActor
enum ActivityStepText {
    static let pieceLength = 1024
    private struct Measure: Hashable {
        let text: String
        let wraps: Bool
        let font: UIFont
        let width: CGFloat
    }
    struct Piece: Hashable {
        let key: String
        let stepID: String
        let wraps: Bool
        let text: String
    }
    struct Change: Equatable {
        var arrived: Set<String> = []
        var continued: Set<String> = []
        var departed: Set<String> = []
        nonisolated init(from old: [Piece], to new: [Piece]) {
            let oldKeys = Set(old.map(\.key))
            let oldSteps = Set(old.map(\.stepID))
            for piece in new where !oldKeys.contains(piece.key) {
                if oldSteps.contains(piece.stepID) { continued.insert(piece.key) } else { arrived.insert(piece.key) }
            }
            departed = oldKeys.subtracting(new.map(\.key))
        }
    }
    struct ThoughtSetting: Equatable {
        let lineSpacing: CGFloat
        let drop: CGFloat
    }

    private static var heights = BoundedCache<Measure, CGFloat>(capacity: 512)
    private static var thoughtSettings: [UIFont: ThoughtSetting] = [:]
    private static let sizing = UILabel()
    private static let thoughtSizing = LTXAnimatableLabel()

    nonisolated static func pieces(of steps: [MessageListView.ActivitySummary.InlineStep]) -> [Piece] {
        steps.flatMap { step in
            pieces(of: step).enumerated().map { Piece(key: "\(step.id)#\($0)", stepID: step.id, wraps: step.kind == .thought, text: $1) }
        }
    }
    nonisolated static func pieces(of step: MessageListView.ActivitySummary.InlineStep) -> [String] {
        step.kind == .thought ? pieces(of: step.text) : [step.text]
    }

    // Split long thoughts at single newlines past pieceLength so earlier pieces stay stable while streaming.
    nonisolated static func pieces(of text: String) -> [String] {
        let utf8 = text.utf8
        guard utf8.count > pieceLength else { return [text] }
        var pieces: [String] = []
        var start = utf8.startIndex
        var index = start
        var length = 0
        var previous: UInt8 = 0
        let newline = UInt8(ascii: "\n")
        while index != utf8.endIndex {
            let byte = utf8[index]
            if byte == newline, previous != newline, length >= pieceLength {
                pieces.append(String(text[start ..< index]))
                start = utf8.index(after: index)
                index = start
                length = 0
                previous = byte
                continue
            }
            previous = byte
            length += 1
            index = utf8.index(after: index)
        }
        pieces.append(String(text[start ..< utf8.endIndex]))
        return pieces
    }

    static func configure(_ label: UILabel, wraps: Bool, font: UIFont) {
        if label.font != font { label.font = font }
        label.textColor = .secondaryLabel
        label.numberOfLines = wraps ? 0 : 1
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
    }

    static func makeThoughtLabel() -> LTXAnimatableLabel {
        LTXAnimatableLabel().with {
            $0.animator = LTXFadeInAnimator(configuration: ChatMarkdownView.reveal)
            $0.isUserInteractionEnabled = false
            $0.isAccessibilityElement = true
            $0.accessibilityTraits = .staticText
        }
    }

    // Match Litext's first-line baseline and leading to UILabel for each font.
    static func thoughtSetting(for font: UIFont) -> ThoughtSetting {
        if let setting = thoughtSettings[font] { return setting }
        let fitting = CGSize(width: 1024, height: CGFloat.greatestFiniteMagnitude)
        configure(sizing, wraps: true, font: font)
        sizing.text = "A"
        let oneLine = sizing.sizeThatFits(fitting).height
        sizing.text = "A\nA"
        let twoLines = sizing.sizeThatFits(fitting).height
        let baseline = font.ascender + (ceil(oneLine) - oneLine) / 2
        thoughtSizing.attributedText = NSAttributedString(string: "A\nA", attributes: [.font: font])
        thoughtSizing.frame = CGRect(origin: .zero, size: thoughtSizing.sizeThatFits(fitting))
        thoughtSizing.layoutIfNeeded()
        let baselines = thoughtSizing.layoutLines.map { thoughtSizing.viewRect(fromLayoutRect: CGRect(origin: $0.baselineOrigin, size: .zero)).minY }
        var setting = ThoughtSetting(lineSpacing: 0, drop: 0)
        if baselines.count == 2 {
            let scale = max(sizing.traitCollection.displayScale, 1)
            setting = ThoughtSetting(
                lineSpacing: max(0, twoLines - oneLine - (baselines[1] - baselines[0])),
                drop: (max(0, baseline - baselines[0]) * scale).rounded() / scale,
            )
        }
        thoughtSettings[font] = setting
        return setting
    }

    static func thoughtText(_ text: String, font: UIFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.secondaryLabel,
            .paragraphStyle: NSMutableParagraphStyle().with { $0.lineSpacing = thoughtSetting(for: font).lineSpacing },
        ])
    }

    static func height(of text: String, wraps: Bool, font: UIFont, width: CGFloat) -> CGFloat {
        heights.value(for: Measure(text: text, wraps: wraps, font: font, width: width)) {
            let fitting = CGSize(width: width, height: .greatestFiniteMagnitude)
            if wraps {
                thoughtSizing.attributedText = thoughtText(text, font: font)
                return ceil(thoughtSizing.sizeThatFits(fitting).height)
            }
            configure(sizing, wraps: false, font: font)
            sizing.text = text
            return ceil(sizing.sizeThatFits(fitting).height)
        }
    }

    static func height(of step: MessageListView.ActivitySummary.InlineStep, font: UIFont, width: CGFloat) -> CGFloat {
        let wraps = step.kind == .thought
        return pieces(of: step).reduce(0) { $0 + height(of: $1, wraps: wraps, font: font, width: width) }
    }
}
