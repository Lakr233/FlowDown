import AlertController
import ListViewKit
import Litext
import MarkdownView
import UIKit

struct BoundedCache<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]
    let capacity: Int
    init(capacity: Int) { self.capacity = capacity }
    mutating func value(for key: Key, compute: () -> Value) -> Value {
        if let existing = storage[key] { return existing }
        if storage.count >= capacity { storage.removeAll() }
        let value = compute()
        storage[key] = value
        return value
    }
}

extension String {
    var singleLine: String { split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

extension CGRect {
    func mirrored(across span: CGRect) -> CGRect {
        CGRect(x: span.minX + span.maxX - maxX, y: minY, width: width, height: height)
    }
}

extension UILabel {
    static func chatLabel(
        text: String? = nil, font: UIFont? = nil, color: UIColor? = nil,
        lines: Int = 1, alignment: NSTextAlignment = .natural, dynamicType: Bool = false,
    ) -> UILabel {
        UILabel().with {
            $0.text = text
            if let font { $0.font = font }
            if let color { $0.textColor = color }
            $0.numberOfLines = lines
            $0.textAlignment = alignment
            $0.adjustsFontForContentSizeCategory = dynamicType
        }
    }
}

extension UIViewController {
    func presentSimpleAlert(
        title: String.LocalizationValue, message: String.LocalizationValue,
        cancel: String.LocalizationValue? = nil, confirm: String.LocalizationValue = "OK",
        confirmAttribute: ActionContext.Action.Attribute = .accent, onConfirm: @escaping @MainActor () -> Void = {},
    ) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            if let cancel { context.addAction(title: cancel) { context.dispose() } }
            context.addAction(title: confirm, attribute: confirmAttribute) { context.dispose(onConfirm) }
        }
        present(alert, animated: true)
    }
}

extension UIView {
    var laysOutRightToLeft: Bool { effectiveUserInterfaceLayoutDirection == .rightToLeft }
    func directionalFrame(_ frame: CGRect, across span: CGRect? = nil) -> CGRect {
        laysOutRightToLeft ? frame.mirrored(across: span ?? bounds) : frame
    }
    func walkDescendants(_ visit: (UIView) -> Bool) {
        var queue = subviews
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            if visit(view) { return }
            queue.append(contentsOf: view.subviews)
        }
    }
}

final class MessageAccentGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    private var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        gradient.startPoint = CGPoint(x: 0.6, y: 0)
        gradient.endPoint = CGPoint(x: 0.4, y: 1)
        updateColors()
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateColors()
    }

    func updateColors(for traits: UITraitCollection? = nil) {
        let accent = UIColor.accent.resolvedColor(with: traits ?? traitCollection)
        gradient.colors = [accent.withAlphaComponent(0.10).cgColor, accent.withAlphaComponent(0.15).cgColor]
    }
}

class MessageListRowView: ListRowView, UIContextMenuInteractionDelegate {
    var theme: MarkdownTheme = .default {
        didSet {
            themeDidUpdate()
            setNeedsLayout()
        }
    }
    let contentView = UIView()
    var contextMenuProvider: ((CGPoint) -> UIMenu?)?
    private var liftedPreview: UITargetedPreview?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        addSubview(contentView)
        contentView.isUserInteractionEnabled = true
        contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        setup()
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func setup() {}
    func themeDidUpdate() {}

    override func layoutSubviews() {
        themeDidUpdate()
        super.layoutSubviews()
        let insets = MessageListView.listRowInsets(for: bounds.width)
        contentView.frame = CGRect(x: insets.left, y: 0, width: bounds.width - insets.horizontal, height: bounds.height - insets.bottom)
    }

    // Route right-clicks outside active text selections to the row context menu.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        guard event?.buttonMask == .secondary, let view else { return view }
        var current: UIView? = view
        while let candidate = current, candidate !== self {
            if let label = candidate as? TextLabelView { return label.selectionContains(point, from: self) ? view : contentView }
            current = candidate.superview
        }
        return view
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        contextMenuProvider = nil
        walkDescendants {
            ($0 as? TextLabelView)?.clearSelection()
            return false
        }
    }

    func contextMenuInteraction(_: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu = contextMenuProvider?(location) else { return nil }
        return .init(identifier: nil, previewProvider: nil) { _ in menu }
    }

    /// What the long-press card shows, in `contentView` coordinates; `height` is the tallest the card can be.
    func contextMenuPreviewContent(showingAtMost _: CGFloat) -> MessageContextMenuPreview.Content {
        .init(rect: contentView.bounds)
    }

    /// Draws what the card shows, in `contentView` coordinates. Rows whose card draws a backdrop itself (the bubble)
    /// leave it out. Drawn from the layer tree so tiled replies (>4096pt) draw even when their top is off screen.
    func drawContextMenuPreviewContent(in context: CGContext) {
        contentView.layer.render(in: context)
    }

    func contextMenuInteraction(_: UIContextMenuInteraction, configuration _: UIContextMenuConfiguration, highlightPreviewForItemWithIdentifier _: any NSCopying) -> UITargetedPreview? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            liftedPreview = makeContextMenuPreview()
            return liftedPreview
        #endif
    }

    func contextMenuInteraction(_: UIContextMenuInteraction, configuration _: UIContextMenuConfiguration, dismissalPreviewForItemWithIdentifier _: any NSCopying) -> UITargetedPreview? {
        contentView.window == nil ? nil : liftedPreview
    }

    // The row stays as it is the whole time, under the opaque card. As the card settles back, the lines under its
    // ellipsis return, so it lands on the row looking exactly like it.
    func contextMenuInteraction(_: UIContextMenuInteraction, willEndFor _: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        let ending = liftedPreview
        guard let animator else {
            liftedPreview = nil
            return
        }
        if let card = ending?.view as? MessagePreviewCardView { animator.addAnimations { card.revealContinuation() } }
        animator.addCompletion { [weak self] in
            if let self, liftedPreview === ending { liftedPreview = nil }
        }
    }

    /// The card the long-press preview lifts: the message at its real size on an opaque card in the conversation's
    /// colour, cut between lines with an ellipsis row when it is too tall to leave room for the menu.
    func makeContextMenuPreview() -> UITargetedPreview? {
        guard let window = contentView.window else { return nil }
        layoutIfNeeded()
        let maximumHeight = MessageContextMenuPreview.maximumHeight(forAvailableHeight: window.bounds.inset(by: window.safeAreaInsets).height)
        let content = contextMenuPreviewContent(showingAtMost: maximumHeight)
        guard content.rect.width >= 1, content.rect.height >= 1 else { return nil }
        let layout = MessageContextMenuPreview.layout(of: content, maximumHeight: maximumHeight)
        let region = content.rect.insetBy(dx: -content.padding, dy: -content.padding)
        let captured = CGRect(x: region.minX, y: region.minY, width: region.width, height: layout.height)

        let format = UIGraphicsImageRendererFormat(for: traitCollection)
        format.opaque = false
        let image = UIGraphicsImageRenderer(bounds: captured, format: format).image { drawContextMenuPreviewContent(in: $0.cgContext) }
        let local = { (rect: CGRect) in rect.offsetBy(dx: -captured.minX, dy: -captured.minY) }
        let text = local(content.textFrame ?? content.rect)
        let background = UIColor.background.resolvedColor(with: traitCollection)
        let card = MessagePreviewCardView(
            image: image, layout: layout, width: captured.width, padding: content.padding, cornerRadius: content.cornerRadius,
            background: background, bubble: content.bubble.map(local),
            ellipsisLeading: laysOutRightToLeft ? text.maxX : text.minX, ellipsisFont: theme.fonts.body,
            traits: traitCollection, rightToLeft: laysOutRightToLeft,
        )

        let scrollView = nearestScrollView
        let visible = scrollView.map { contentView.convert($0.bounds.inset(by: $0.adjustedContentInset), from: $0) }
            ?? contentView.convert(window.bounds.inset(by: window.safeAreaInsets), from: window)
        let top = MessageContextMenuPreview.top(ofHeight: layout.height, showing: region.minY ... region.maxY, visibleFrom: visible.minY)
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = background
        parameters.visiblePath = UIBezierPath(roundedRect: card.bounds, cornerRadius: content.cornerRadius)
        let target = UIPreviewTarget(container: contentView, center: CGPoint(x: captured.midX, y: top + layout.height / 2))
        return UITargetedPreview(view: card, parameters: parameters, target: target)
    }
}

final class HintMessageView: MessageListRowView {
    /// Space around the text on every side.
    static let inset: CGFloat = 8
    private let label = UILabel.chatLabel(lines: 0, alignment: .center).with { $0.alpha = 0.5 }
    var text: String? {
        get { label.text }
        set { label.text = newValue }
    }
    override func setup() {
        contentView.addSubview(label)
        themeDidUpdate()
    }
    override func themeDidUpdate() {
        label.textColor = theme.colors.body
        label.font = theme.fonts.footnote
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = contentView.bounds.insetBy(dx: Self.inset, dy: Self.inset)
    }

    /// One line of `font` with the inset above and below. Text too long for `width` wraps, and the row grows by the
    /// height the label needs for the extra lines, with the line spacing of the font.
    static func height(for text: String, font: UIFont, width: CGFloat) -> CGFloat {
        let oneLine = ceil(font.lineHeight + inset * 2)
        let textWidth = width - inset * 2
        guard textWidth > 0, !text.isEmpty else { return oneLine }
        sizingLabel.font = font
        sizingLabel.text = text
        let textHeight = sizingLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        return max(oneLine, ceil(textHeight + inset * 2))
    }

    private static let sizingLabel = UILabel.chatLabel(lines: 0, alignment: .center)
}

final class ActivityReportingView: MessageListRowView {
    private let label = ThinkingStatusLabel()
    var text: String? {
        get { label.text }
        set {
            let text = newValue?.isEmpty == true ? String(localized: "Thinking…") : newValue
            label.text = text
            label.accessibilityLabel = text
        }
    }
    override func setup() {
        label.animationIdentity = "ActivityReporting"
        label.isThinking = true
        label.onShownTextChange = { [weak self] in self?.setNeedsLayout() }
        contentView.addSubview(label)
    }
    override func themeDidUpdate() { label.font = theme.fonts.body }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(contentView.bounds.width, label.shownTextWidth + 2)
        label.frame = contentView.directionalFrame(CGRect(x: 0, y: 0, width: width, height: Self.height(font: theme.fonts.body)))
    }
    static func height(font: UIFont) -> CGFloat { ceil(font.lineHeight) }
}
