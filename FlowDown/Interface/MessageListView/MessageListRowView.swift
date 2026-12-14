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

    private func updateColors() {
        let accent = UIColor.accent.resolvedColor(with: traitCollection)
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
    private var hidesContentUnderMenu = false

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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { showContentAfterMenu() }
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

    /// The part of the row the long-press preview lifts, in `contentView` coordinates.
    func contextMenuPreviewShape(showingAtMost _: CGFloat) -> MessageContextMenuPreview.Shape {
        .init(rect: contentView.bounds, cornerRadius: MessageContextMenuPreview.cornerRadius, padding: 0)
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

    // The row stays put while the copy lifts, hides only while the menu is up (so the copy is not seen twice when
    // the menu moves it), and fades back in as the copy settles onto it.
    func contextMenuInteraction(_: UIContextMenuInteraction, willDisplayMenuFor _: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        guard liftedPreview != nil else { return }
        hidesContentUnderMenu = true
        let hide = { [weak self] in
            guard let self, hidesContentUnderMenu, liftedPreview?.view.window != nil else { return }
            UIView.animate(withDuration: 0.15) { self.contentView.alpha = 0 }
        }
        if let animator { animator.addCompletion(hide) } else { hide() }
    }

    func contextMenuInteraction(_: UIContextMenuInteraction, willEndFor _: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        hidesContentUnderMenu = false
        guard let animator else {
            showContentAfterMenu()
            liftedPreview = nil
            return
        }
        // Fade the row back in as the copy settles onto it rather than popping it in under the copy mid-flight.
        if contentView.alpha != 1 { animator.addAnimations { [weak self] in self?.contentView.alpha = 1 } }
        let ending = liftedPreview
        animator.addCompletion { [weak self] in
            guard let self else { return }
            showContentAfterMenu()
            if liftedPreview === ending { liftedPreview = nil }
        }
    }

    /// Snapshots the shape at its real size over a conversation-coloured backing, cut to the top and faded out when it is
    /// too tall to leave room for the menu.
    func makeContextMenuPreview() -> UITargetedPreview? {
        guard let window = contentView.window else { return nil }
        layoutIfNeeded()
        let maximumHeight = MessageContextMenuPreview.maximumHeight(forAvailableHeight: window.bounds.inset(by: window.safeAreaInsets).height)
        let shape = contextMenuPreviewShape(showingAtMost: maximumHeight)
        let region = shape.rect.insetBy(dx: -shape.padding, dy: -shape.padding)
        guard region.width >= 1, region.height >= 1 else { return nil }
        let shown = MessageContextMenuPreview.shownHeight(for: region.height, maximumHeight: maximumHeight)
        let scrollView = nearestScrollView
        let visible = scrollView.map { contentView.convert($0.bounds.inset(by: $0.adjustedContentInset), from: $0) }
            ?? contentView.convert(window.bounds.inset(by: window.safeAreaInsets), from: window)
        let top = MessageContextMenuPreview.top(ofHeight: shown.height, showing: region.minY ... region.maxY, visibleFrom: visible.minY)

        let captured = CGRect(x: region.minX, y: region.minY, width: region.width, height: shown.height)
        let format = UIGraphicsImageRendererFormat(for: traitCollection)
        format.opaque = false
        // Render from the layer tree so tiled replies (>4096pt) draw even when their top is off screen.
        let image = UIGraphicsImageRenderer(bounds: captured, format: format).image { contentView.layer.render(in: $0.cgContext) }

        let view = UIView(frame: CGRect(origin: .zero, size: captured.size))
        let solid = CGRect(x: 0, y: 0, width: captured.width, height: captured.height - shown.fadeHeight)
        // Separate pieces (photos, file chips, the bubble) each keep their own outline, so nothing shows between or beside them.
        let outline = { (bounds: CGRect) -> UIBezierPath in
            shape.pieces.isEmpty
                ? UIBezierPath(roundedRect: bounds, cornerRadius: shape.cornerRadius)
                : MessageContextMenuPreview.outline(of: shape.pieces, from: captured.origin, within: bounds)
        }
        let visiblePath = outline(view.bounds)
        view.addSubview(UIView(frame: view.bounds).with {
            $0.backgroundColor = UIColor.background.resolvedColor(with: traitCollection)
            if shape.pieces.isEmpty {
                $0.layer.cornerRadius = shape.cornerRadius
                $0.layer.cornerCurve = .continuous
            } else {
                // Only under the pieces, which are tinted over the conversation colour in the row too.
                $0.layer.mask = CAShapeLayer().with { $0.path = visiblePath.cgPath }
            }
        })
        view.addSubview(UIImageView(image: image).with { $0.frame = view.bounds })
        if shown.fadeHeight > 0 { view.layer.mask = MessageContextMenuPreview.fadeMask(size: captured.size, fadeHeight: shown.fadeHeight) }

        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = visiblePath
        if shown.fadeHeight > 0 { parameters.shadowPath = outline(solid) }
        let target = UIPreviewTarget(container: contentView, center: CGPoint(x: captured.midX, y: top + captured.height / 2))
        return UITargetedPreview(view: view, parameters: parameters, target: target)
    }

    private func showContentAfterMenu() {
        hidesContentUnderMenu = false
        guard contentView.alpha != 1 || contentView.layer.animation(forKey: "opacity") != nil else { return }
        contentView.layer.removeAnimation(forKey: "opacity")
        UIView.performWithoutAnimation { contentView.alpha = 1 }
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
