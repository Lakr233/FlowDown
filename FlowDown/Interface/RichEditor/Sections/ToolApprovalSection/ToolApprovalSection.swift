import Foundation
import UIKit

final class ToolApprovalSection: EditorSectionView {
    var onDecision: ((ModelToolApprovalRequest, ModelToolApprovalDecision) -> Void)?
    private(set) var request: ModelToolApprovalRequest?
    var isPresenting: Bool { request != nil }

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let sourceLabel = UILabel()
    private var detailViews: [UIView] = []
    /// Whether the user asked to see the code of the request on the card; every new request starts with it hidden.
    private(set) var showsCode = false
    private let textScroll = UIScrollView()
    private lazy var approveButton = makeActionButton(title: String(localized: "Allow"), filled: true, decision: .approve)
    private lazy var denyButton = makeActionButton(title: String(localized: "Don’t Allow"), filled: false, decision: .deny)
    private let inset: CGFloat = 14
    private let gap: CGFloat = 10

    override func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .accent
        iconView.preferredSymbolConfiguration = .init(textStyle: .headline)
        configureLabel(titleLabel, style: .headline, color: .label)
        titleLabel.accessibilityTraits.insert(.header)
        configureLabel(sourceLabel, style: .subheadline, color: .secondaryLabel)
        textScroll.contentInsetAdjustmentBehavior = .never
        [iconView, titleLabel, sourceLabel].forEach(textScroll.addSubview)
        [textScroll, denyButton, approveButton].forEach(addSubview)
        applyVisibility(false)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.setNeedsLayout() }
    }

    func show(_ request: ModelToolApprovalRequest?) {
        guard self.request != request else { return }
        self.request = request
        showsCode = false
        if let request { setText(of: request) }
        applyVisibility(isPresenting)
        heightPublisher.send(isPresenting ? layoutContent() : 0)
        if isPresenting { UIAccessibility.post(notification: .screenChanged, argument: titleLabel) }
    }

    private func makeActionButton(title: String, filled: Bool, decision: ModelToolApprovalDecision) -> UIButton {
        var style = filled ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
        if filled { style.baseBackgroundColor = .accent }
        style.baseForegroundColor = filled ? .white : .label
        style.cornerStyle = .medium
        style.titleLineBreakMode = .byTruncatingTail
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attrs = $0
            let headline = UIFont.preferredFont(forTextStyle: .headline)
            attrs.font = filled ? .systemFont(ofSize: headline.pointSize, weight: .semibold) : headline
            return attrs
        }
        let button = UIButton(type: .system)
        button.configuration = style
        button.setTitle(title, for: .normal)
        button.addAction(UIAction { [weak self] _ in
            guard let self, let request else { return }
            onDecision?(request, decision)
        }, for: .touchUpInside)
        return button
    }

    private func applyVisibility(_ visible: Bool) {
        alpha = visible ? 1 : 0
        isUserInteractionEnabled = visible
        accessibilityElementsHidden = !visible
    }

    private func setText(of request: ModelToolApprovalRequest) {
        iconView.image = UIImage(systemName: request.icon) ?? UIImage(systemName: "hammer")
        titleLabel.text = request.toolName
        sourceLabel.text = request.source
        sourceLabel.isHidden = request.source == nil
        detailViews.forEach { $0.removeFromSuperview() }
        detailViews = []
        if let code = request.code {
            // The model's reason and the time limit come first; the code itself waits behind View Details.
            if let reason = request.reason {
                let header = makeLabel(String(localized: "Model’s Reason"), style: .footnote, color: .secondaryLabel)
                header.accessibilityTraits.insert(.header)
                detailViews.append(header)
                detailViews.append(makeLabel(reason, style: .body, color: .label))
            }
            if let summary = request.summary { detailViews.append(makeLabel(summary, style: .callout, color: .secondaryLabel)) }
            detailViews.append(showsCode ? makeCodeLabel(code) : makeDetailsButton())
        } else {
            setArgumentText(of: request)
        }
        detailViews.forEach(textScroll.addSubview)
        textScroll.contentOffset = .zero
    }

    private func setArgumentText(of request: ModelToolApprovalRequest) {
        if let reason = request.reason { detailViews.append(makeLabel(reason, style: .body, color: .label)) }
        if let summary = request.summary {
            detailViews.append(makeLabel(summary, style: .callout, color: .secondaryLabel))
        } else {
            for row in ToolArgumentLabel.rows(of: request.arguments, order: request.argumentOrder, title: request.toolName) {
                if let label = row.label {
                    let header = makeLabel(label, style: .footnote, color: .secondaryLabel)
                    header.accessibilityTraits.insert(.header)
                    detailViews.append(header)
                }
                detailViews.append(makeLabel(row.value, style: .callout, color: .label))
            }
        }
    }

    private func configureLabel(_ label: UILabel, style: UIFont.TextStyle, color: UIColor) {
        label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = 0
    }

    private func makeLabel(_ text: String, style: UIFont.TextStyle, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        configureLabel(label, style: style, color: color)
        return label
    }

    private func makeDetailsButton() -> UIButton {
        var style = UIButton.Configuration.plain()
        style.title = String(localized: "View Details")
        style.image = UIImage(systemName: "chevron.down")
        style.imagePlacement = .trailing
        style.imagePadding = 4
        style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .small)
        style.baseForegroundColor = .accent
        // Flush with the text above, with room above and below to tap.
        style.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)
        style.titleLineBreakMode = .byWordWrapping
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attrs = $0
            attrs.font = .preferredFont(forTextStyle: .callout)
            return attrs
        }
        let button = UIButton(type: .system)
        button.configuration = style
        button.contentHorizontalAlignment = .leading
        button.addAction(UIAction { [weak self] _ in self?.revealCode() }, for: .touchUpInside)
        return button
    }

    /// Swaps View Details for the code, then grows the card; the code is laid out before the card animates so it does not fly in.
    private func revealCode() {
        guard let request, let code = request.code, !showsCode,
              let index = detailViews.firstIndex(where: { $0 is UIButton }) else { return }
        showsCode = true
        let codeLabel = makeCodeLabel(code)
        UIView.performWithoutAnimation {
            detailViews[index].removeFromSuperview()
            detailViews[index] = codeLabel
            textScroll.addSubview(codeLabel)
            _ = layoutText(width: contentWidth)
        }
        let grow = { [self] in heightPublisher.send(layoutContent()) }
        if window != nil, !UIAccessibility.isReduceMotionEnabled, let host = superview {
            host.doWithAnimation(grow)
        } else {
            UIView.performWithoutAnimation(grow)
        }
        // When a long reason pushes the code below the fold, scroll its first lines into view.
        let top = min(max(0, codeLabel.frame.minY - gap), max(0, textScroll.contentSize.height - textScroll.bounds.height))
        if codeLabel.frame.minY + 44 > textScroll.bounds.maxY, top > textScroll.contentOffset.y {
            textScroll.setContentOffset(CGPoint(x: 0, y: top), animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
        }
        UIAccessibility.post(notification: .layoutChanged, argument: codeLabel)
    }

    private func makeCodeLabel(_ code: String) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        label.attributedText = ToolApprovalCode.attributed(code)
        return label
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if isPresenting { heightPublisher.send(layoutContent()) }
    }

    private var contentWidth: CGFloat { max(1, bounds.width - inset * 2) }

    private func layoutContent() -> CGFloat {
        let contentWidth = self.contentWidth
        let bottom = layoutText(width: contentWidth)
        textScroll.contentSize = CGSize(width: contentWidth, height: bottom)
        textScroll.frame = CGRect(x: inset, y: inset, width: contentWidth, height: min(bottom, (window?.bounds.height ?? .greatestFiniteMagnitude) / 2))

        let buttonHeight = max(44, ceil(UIFont.preferredFont(forTextStyle: .headline).lineHeight + 22))
        let buttonWidth = (contentWidth - gap) / 2
        let buttonY = textScroll.frame.maxY + inset
        let leading = CGRect(x: inset, y: buttonY, width: buttonWidth, height: buttonHeight)
        let trailing = CGRect(x: inset + buttonWidth + gap, y: buttonY, width: buttonWidth, height: buttonHeight)
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        denyButton.frame = isRTL ? trailing : leading
        approveButton.frame = isRTL ? leading : trailing
        return buttonY + buttonHeight + inset
    }

    /// Lays out what scrolls, from the title down to the last detail, and returns where it ends.
    private func layoutText(width contentWidth: CGFloat) -> CGFloat {
        let fitHeight: (UIView, CGFloat) -> CGFloat = { ceil($0.sizeThatFits(CGSize(width: $1, height: .greatestFiniteMagnitude)).height) }
        let iconSide = ceil(titleLabel.font.lineHeight)
        let titleX = iconSide + 8
        let titleWidth = max(1, contentWidth - titleX)
        iconView.frame = CGRect(x: 0, y: 0, width: iconSide, height: iconSide)
        titleLabel.frame = CGRect(x: titleX, y: 0, width: titleWidth, height: max(iconSide, fitHeight(titleLabel, titleWidth)))
        var bottom = titleLabel.frame.maxY
        if !sourceLabel.isHidden {
            sourceLabel.frame = CGRect(x: titleX, y: bottom + 2, width: titleWidth, height: fitHeight(sourceLabel, titleWidth))
            bottom = sourceLabel.frame.maxY
        }
        for (index, detail) in detailViews.enumerated() {
            let spacing: CGFloat = (index > 0 && detailViews[index - 1].accessibilityTraits.contains(.header)) ? 2 : gap
            if detail is UIButton {
                // As wide as its title, so only the words take the tap, on the reading side.
                let size = detail.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
                let width = min(contentWidth, ceil(size.width))
                let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? contentWidth - width : 0
                detail.frame = CGRect(x: x, y: bottom + spacing, width: width, height: ceil(size.height))
            } else {
                detail.frame = CGRect(x: 0, y: bottom + spacing, width: contentWidth, height: fitHeight(detail, contentWidth))
            }
            bottom = detail.frame.maxY
        }
        return bottom
    }
}

/// Code on the approval card: monospaced, laid out left to right, and with every character that
/// would not show as itself (controls, bidirectional overrides, zero-width and other invisible or
/// blank characters) written out as a highlighted `\u{…}` escape, so what the user reads is what runs.
enum ToolApprovalCode {
    struct Revealed: Equatable {
        let text: String
        /// UTF-16 ranges of the escapes in `text`.
        let escapes: [NSRange]
    }

    static func reveal(_ code: String) -> Revealed {
        var text = ""
        var length = 0
        var escapes: [NSRange] = []
        for scalar in code.unicodeScalars {
            guard isHidden(scalar) else {
                text.unicodeScalars.append(scalar)
                length += scalar.utf16.count
                continue
            }
            let hex = String(scalar.value, radix: 16, uppercase: true)
            let escape = "\\u{\(String(repeating: "0", count: max(0, 4 - hex.count)))\(hex)}"
            escapes.append(NSRange(location: length, length: escape.utf16.count))
            text += escape
            length += escape.utf16.count
        }
        return Revealed(text: text, escapes: escapes)
    }

    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\t" || scalar == " " { return false }
        let properties = scalar.properties
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .surrogate, .unassigned:
            return true
        default:
            return properties.isDefaultIgnorableCodePoint || properties.isVariationSelector
        }
    }

    static func attributed(_ code: String) -> NSAttributedString {
        let revealed = reveal(code)
        let base = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .monospacedSystemFont(ofSize: base.pointSize - 1, weight: .regular))
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = .leftToRight
        paragraph.lineBreakMode = .byCharWrapping
        let text = NSMutableAttributedString(string: revealed.text, attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph])
        for range in revealed.escapes {
            text.addAttributes([.foregroundColor: UIColor.systemOrange, .backgroundColor: UIColor.systemOrange.withAlphaComponent(0.15)], range: range)
        }
        return text
    }
}

enum ToolArgumentLabel {
    struct Row: Equatable {
        let label: String?
        let value: String
    }

    static func rows(of json: String, order: [String], title: String, bundle: Bundle = .main) -> [Row] {
        guard !json.isEmpty else { return [] }
        guard let decoded = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])) as? [String: Any] else {
            return [Row(label: nil, value: json)]
        }
        let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return decoded
            .filter { !($0.value is NSNull) && !($0.key == "reason" && ($0.value as? String) == title) }
            .sorted { (position[$0.key] ?? .max, $0.key) < (position[$1.key] ?? .max, $1.key) }
            .map { Row(label: text(for: $0.key, bundle: bundle), value: value($0.value, bundle: bundle)) }
            .filter { !$0.value.isEmpty }
    }

    static func value(_ value: Any, bundle: Bundle = .main) -> String {
        if let number = value as? NSNumber, number.isBool {
            return number.boolValue ? String(localized: "Yes", bundle: bundle) : String(localized: "No", bundle: bundle)
        }
        return ToolCallDetail.text(of: value)
    }

    static func text(for key: String, bundle: Bundle = .main) -> String { known(key, bundle: bundle) ?? words(of: key) }

    static func known(_ key: String, bundle: Bundle = .main) -> String? {
        switch key {
        case "start_date": String(localized: "Start Date", bundle: bundle)
        case "end_date": String(localized: "End Date", bundle: bundle)
        case "calendar_name": String(localized: "Calendar", bundle: bundle)
        case "query": String(localized: "Search Query", bundle: bundle)
        case "include_all_day", "include_all_day_events": String(localized: "Include All-Day Events", bundle: bundle)
        case "ics_file": String(localized: "Event Data", bundle: bundle)
        case "title": String(localized: "Title", bundle: bundle)
        case "all_day": String(localized: "All Day", bundle: bundle)
        case "location": String(localized: "Location", bundle: bundle)
        case "notes": String(localized: "Notes", bundle: bundle)
        case "url": String(localized: "URL", bundle: bundle)
        case "alert_minutes": String(localized: "Alert (Minutes Before)", bundle: bundle)
        case "event_id": String(localized: "Event ID", bundle: bundle)
        case "span": String(localized: "Scope", bundle: bundle)
        case "status": String(localized: "Status", bundle: bundle)
        case "list_name": String(localized: "List", bundle: bundle)
        case "due_date": String(localized: "Due Date", bundle: bundle)
        case "alert_date": String(localized: "Alert Date", bundle: bundle)
        case "priority": String(localized: "Priority", bundle: bundle)
        case "reminder_id": String(localized: "Reminder ID", bundle: bundle)
        case "completed": String(localized: "Completed", bundle: bundle)
        case "due_start_date": String(localized: "Earliest Due Date", bundle: bundle)
        case "due_end_date": String(localized: "Latest Due Date", bundle: bundle)
        case "alert_start_date": String(localized: "Earliest Alert", bundle: bundle)
        case "alert_end_date": String(localized: "Latest Alert", bundle: bundle)
        case "completed_start_date": String(localized: "Earliest Completion Date", bundle: bundle)
        case "completed_end_date": String(localized: "Latest Completion Date", bundle: bundle)
        case "offset": String(localized: "Offset", bundle: bundle)
        case "max_length": String(localized: "Max Length", bundle: bundle)
        case "locale": String(localized: "Locale", bundle: bundle)
        case "clear_notes": String(localized: "Clear Notes", bundle: bundle)
        case "clear_due_date": String(localized: "Clear Due Date", bundle: bundle)
        case "clear_priority": String(localized: "Clear Priority", bundle: bundle)
        case "script": String(localized: "Details", bundle: bundle)
        case "timeout": String(localized: "Timeout (Seconds)", bundle: bundle)
        default: nil
        }
    }

    static func words(of key: String) -> String {
        let chars = Array(key)
        let isAllCaps = !chars.contains { $0.isLowercase }
        var words: [String] = []
        var current = ""
        for (index, char) in chars.enumerated() {
            if char == "_" || char == "-" || char == "." || char.isWhitespace {
                if !current.isEmpty { words.append(current) }
                current = ""
                continue
            }
            if !current.isEmpty, char.isUppercase {
                let prev = chars[index - 1]
                let next = index + 1 < chars.count ? chars[index + 1] : nil
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && next?.isLowercase == true) {
                    words.append(current)
                    current = ""
                }
            }
            current.append(char)
        }
        if !current.isEmpty { words.append(current) }
        guard !words.isEmpty else { return key }
        let sentence = words.map { (!isAllCaps && $0.count > 1 && !$0.contains { $0.isLowercase }) ? $0 : $0.lowercased() }.joined(separator: " ")
        return sentence.prefix(1).uppercased() + sentence.dropFirst()
    }
}
