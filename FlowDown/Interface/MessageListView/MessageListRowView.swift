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

/// A row that shows pictures.
protocol AttachmentRowView: MessageListRowView {
    var attachmentHeightLimit: CGFloat { get set }
    var displayScale: CGFloat { get set }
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
    /// The cards whose menu has come up and not yet gone.
    private var cardsInMenus: Set<ObjectIdentifier> = []
    /// The card the row's content is hidden under while its menu is up.
    private var contentHiddenUnder: UITargetedPreview?
    /// A still of the card, put where it lands, that holds the hidden part's place until the menu has gone.
    private var landingStill: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        addSubview(contentView)
        contentView.isUserInteractionEnabled = true
        contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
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

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow !== window { handCardsToWindow() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { showContentAfterMenu() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        handCardsToWindow()
        showContentAfterMenu()
        contextMenuProvider = nil
        accessibilityCustomActions = nil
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
            // A card pressed in whose menu never came up has nothing left to cover.
            for card in cardsOnRow where !cardsInMenus.contains(ObjectIdentifier(card)) { card.removeFromSuperview() }
            liftedPreview = makeContextMenuPreview().map(liftFromRow)
            return liftedPreview
        #endif
    }

    // UIKit lifts a card that is in no window from a host of its own, and as the menu comes up it hands the card to
    // another: for a frame or two the card is gone before it fades back in, with the row already hidden under it. So
    // the card is put on the row, exactly over the part it shows, and lifted from there like any view of the app,
    // which UIKit keeps drawing through the handoff, so the card is never missing from its spot. It never moves.
    private func liftFromRow(_ preview: UITargetedPreview) -> UITargetedPreview {
        let card = preview.view
        card.center = preview.target.container.convert(preview.target.center, to: self)
        addSubview(card)
        return UITargetedPreview(view: card, parameters: preview.parameters)
    }

    /// The cards on the row, lifted or landing.
    private var cardsOnRow: [MessagePreviewCardView] { subviews.compactMap { $0 as? MessagePreviewCardView } }

    /// A row taken off screen or reused while a menu is up leaves the menu's card in the window, where UIKit's copy
    /// of it still draws from, until the menu is gone. A card only pressed in goes at once.
    private func handCardsToWindow() {
        for card in cardsOnRow {
            guard let window, cardsInMenus.contains(ObjectIdentifier(card)) else {
                card.removeFromSuperview()
                continue
            }
            let frame = convert(card.frame, to: window)
            window.addSubview(card)
            card.frame = frame
        }
    }

    /// Where a preview's card sits, in `contentView` coordinates.
    private func cardFrame(of preview: UITargetedPreview) -> CGRect {
        let center = contentView.convert(preview.target.center, from: preview.target.container)
        return CGRect(x: center.x - preview.size.width / 2, y: center.y - preview.size.height / 2, width: preview.size.width, height: preview.size.height)
    }

    // UIKit dissolves a card that is not one of the app's own views as it flies back, long before the dismiss is done.
    // So while the row is hidden the card lands on a still of itself put on the row, which UIKit treats like any view
    // of the app: the card arrives solid, and the still takes over where it lands until the row is back underneath.
    func contextMenuInteraction(_: UIContextMenuInteraction, configuration _: UIContextMenuConfiguration, dismissalPreviewForItemWithIdentifier _: any NSCopying) -> UITargetedPreview? {
        guard contentView.window != nil, let lifted = liftedPreview else { return nil }
        guard contentHiddenUnder === lifted, let card = lifted.view as? MessagePreviewCardView else { return lifted }
        let still = card.landingStill()
        still.center = lifted.target.container.convert(lifted.target.center, to: self)
        landingStill?.removeFromSuperview()
        addSubview(still)
        landingStill = still
        return UITargetedPreview(view: still, parameters: lifted.parameters)
    }

    // While the menu is up the row's content hides under the card, so when UIKit moves the card to make room for the
    // menu the message is never on screen twice. The part the card covers goes at once: the card sits exactly over it,
    // so nothing changes on screen. The rest of the message, below the cut, fades out with the lift.
    func contextMenuInteraction(_: UIContextMenuInteraction, willDisplayMenuFor _: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        guard let preview = liftedPreview, preview.view.window != nil, contentView.window != nil else { return }
        cardsInMenus.insert(ObjectIdentifier(preview.view))
        hideContent(under: preview)
        guard let animator else {
            contentView.alpha = 0
            return
        }
        animator.addAnimations { [weak self] in
            guard let self, contentHiddenUnder === preview else { return }
            contentView.alpha = 0
        }
    }

    // As the card flies back, the lines under its ellipsis return and the rest of the message fades back in around
    // where it lands. The part it lands on shows again only once the dismiss is done, under the still it landed on,
    // so the row and the card are never seen side by side, and the message never blinks out.
    func contextMenuInteraction(_: UIContextMenuInteraction, willEndFor _: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        let ending = liftedPreview
        guard let animator else {
            if endsHiding(for: ending) { showContentAfterMenu() }
            takeAway(ending)
            liftedPreview = nil
            return
        }
        if let card = ending?.view as? MessagePreviewCardView {
            animator.addAnimations { card.revealContinuation() }
            // A card left in the window by a row gone from screen goes with the menu, not where the row was.
            if card.superview !== self { animator.addAnimations { card.alpha = 0 } }
        }
        if let ending, contentHiddenUnder === ending {
            animator.addAnimations { [weak self] in
                guard let self, contentHiddenUnder === ending else { return }
                contentView.alpha = 1
            }
        }
        animator.addCompletion { [weak self] in
            guard let self else {
                ending?.view.removeFromSuperview()
                return
            }
            takeAway(ending)
            if endsHiding(for: ending) { showContentAfterMenu() }
            if liftedPreview === ending { liftedPreview = nil }
        }
    }

    /// Takes away the card of a menu that has gone, wherever it is.
    private func takeAway(_ preview: UITargetedPreview?) {
        guard let card = preview?.view else { return }
        cardsInMenus.remove(ObjectIdentifier(card))
        card.removeFromSuperview()
    }

    /// Whether a menu ending for `ending` brings the row back: not when a newer menu has hidden it under its own card.
    private func endsHiding(for ending: UITargetedPreview?) -> Bool {
        contentHiddenUnder == nil || contentHiddenUnder === ending
    }

    // Leaving the app takes the menu down with it, so the row is never left hidden behind a card that is gone.
    @objc func sceneDidEnterBackground(_ notification: Notification) {
        guard contentHiddenUnder != nil, (notification.object as? UIScene) === window?.windowScene else { return }
        for case let interaction as UIContextMenuInteraction in contentView.interactions {
            interaction.dismissMenu()
        }
        cardsOnRow.forEach { $0.removeFromSuperview() }
        showContentAfterMenu()
    }

    /// Hides the part of the row under the card at once, cutting the card's shape out of the row's content.
    private func hideContent(under preview: UITargetedPreview) {
        contentHiddenUnder = preview
        landingStill?.removeFromSuperview()
        landingStill = nil
        let origin = cardFrame(of: preview).origin
        let card = preview.parameters.visiblePath.map { UIBezierPath(cgPath: $0.cgPath) }
            ?? UIBezierPath(rect: CGRect(origin: .zero, size: preview.size))
        card.apply(CGAffineTransform(translationX: origin.x, y: origin.y))
        let bounds = contentView.bounds
        let shape = UIBezierPath(rect: bounds.insetBy(dx: -bounds.width - 1000, dy: -bounds.height - 1000))
        shape.append(card)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView.layer.mask = CAShapeLayer().with {
            $0.frame = bounds
            $0.fillRule = .evenOdd
            $0.path = shape.cgPath
        }
        CATransaction.commit()
    }

    private func showContentAfterMenu() {
        contentHiddenUnder = nil
        landingStill?.removeFromSuperview()
        landingStill = nil
        guard contentView.layer.mask != nil || contentView.alpha != 1 || contentView.layer.animation(forKey: "opacity") != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView.layer.mask = nil
        CATransaction.commit()
        contentView.layer.removeAnimation(forKey: "opacity")
        UIView.performWithoutAnimation { contentView.alpha = 1 }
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
