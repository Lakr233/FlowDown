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
        return .init {
            guard let snapshot = self.contentView.snapshotView(afterScreenUpdates: false) else { return nil }
            let controller = UIViewController()
            controller.preferredContentSize = self.contentView.bounds.size + CGSize(width: 16, height: 16)
            controller.view.backgroundColor = .systemBackground
            controller.view.addSubview(snapshot)
            snapshot.snp.makeConstraints { $0.edges.equalToSuperview().inset(8) }
            return controller
        } actionProvider: { _ in menu }
    }
}

final class HintMessageView: MessageListRowView {
    private let label = UILabel.chatLabel(alignment: .center).with { $0.alpha = 0.5 }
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
        label.frame = contentView.bounds.insetBy(dx: 8, dy: 8)
    }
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
