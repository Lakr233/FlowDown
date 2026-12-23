import UIKit

final class ErrorMessageView: MessageListRowView {
    static let chevronSpacing: CGFloat = 4
    static let minimumAnchorWidth: CGFloat = 120
    static let maximumLines = 2
    var onOpenDetails: ((UIView, CGRect) -> Void)?

    private let button = UIControl().with {
        $0.isAccessibilityElement = true
        $0.accessibilityTraits = .button
        $0.accessibilityHint = String(localized: "View Details")
    }
    private let label = UILabel.chatLabel(color: .systemRed, lines: ErrorMessageView.maximumLines).with {
        $0.lineBreakMode = .byTruncatingTail
        $0.isAccessibilityElement = false
        $0.isUserInteractionEnabled = false
    }
    private let chevronView = UIImageView().with {
        $0.tintColor = .systemRed
        $0.tintAdjustmentMode = .normal
        $0.contentMode = .center
        $0.isAccessibilityElement = false
        $0.isUserInteractionEnabled = false
    }

    override func setup() {
        [label, chevronView].forEach(button.addSubview)
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            layoutIfNeeded()
            onOpenDetails?(self, detailsAnchor)
        }, for: .touchUpInside)
        contentView.addSubview(button)
        themeDidUpdate()
    }

    func show(_ description: String) {
        let line = Self.line(of: description)
        label.text = line
        button.accessibilityLabel = line
        setNeedsLayout()
    }

    static func line(of description: String) -> String { description.singleLine }
    static func font(from body: UIFont) -> UIFont {
        body.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: body.pointSize) } ?? body
    }
    static func height(for description: String, font body: UIFont, width: CGFloat) -> CGFloat {
        let font = font(from: body)
        return textSize(of: line(of: description), font: font, width: width - chevronSpacing - (chevron(for: font)?.size.width ?? 0)).height
    }

    /// One line is as high as the rows around it; a second one adds the height the label needs for it.
    private static func textSize(of line: String, font: UIFont, width: CGFloat) -> CGSize {
        sizingLabel.font = font
        sizingLabel.text = line
        let size = sizingLabel.sizeThatFits(CGSize(width: max(0, width), height: .greatestFiniteMagnitude))
        let oneLine = ActivitySummaryView.headerHeight(font: font)
        return CGSize(width: min(ceil(size.width), max(0, width)), height: size.height > oneLine * 1.5 ? ceil(size.height) : oneLine)
    }

    private static let sizingLabel = UILabel.chatLabel(lines: ErrorMessageView.maximumLines).with { $0.lineBreakMode = .byTruncatingTail }
    private static func chevron(for font: UIFont) -> UIImage? {
        UIImage(systemName: "chevron.forward", withConfiguration: UIImage.SymbolConfiguration(pointSize: font.pointSize, weight: .heavy, scale: .small))
    }

    override func themeDidUpdate() {
        let font = Self.font(from: theme.fonts.body)
        guard label.font != font else { return }
        label.font = font
        chevronView.image = Self.chevron(for: font)
    }

    var detailsAnchor: CGRect {
        var anchor = button.convert(label.frame.union(chevronView.frame), to: self)
        if anchor.width < Self.minimumAnchorWidth {
            if laysOutRightToLeft { anchor.origin.x = anchor.maxX - Self.minimumAnchorWidth }
            anchor.size.width = Self.minimumAnchorWidth
        }
        return anchor
    }

    override func contextMenuPreviewContent(showingAtMost _: CGFloat) -> MessageContextMenuPreview.Content {
        .init(rect: button.frame, padding: MessageContextMenuPreview.contentPadding)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        label.text = nil
        button.accessibilityLabel = nil
        onOpenDetails = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let chevronSize = chevronView.image?.size ?? .zero
        let text = Self.textSize(of: label.text ?? "", font: label.font, width: contentView.bounds.width - chevronSize.width - Self.chevronSpacing)
        let width = text.width + Self.chevronSpacing + chevronSize.width
        button.frame = contentView.directionalFrame(CGRect(x: 0, y: 0, width: width, height: text.height))
        label.frame = button.directionalFrame(CGRect(x: 0, y: 0, width: text.width, height: text.height))
        chevronView.frame = button.directionalFrame(CGRect(x: text.width + Self.chevronSpacing, y: 0, width: chevronSize.width, height: text.height))
    }
}

final class ErrorDetailController: UIViewController, UIPopoverPresentationControllerDelegate {
    static let width: CGFloat = 300
    static let maximumTextHeight: CGFloat = 220
    static let padding: CGFloat = 16
    static let headerHeight: CGFloat = 30
    static let spacing: CGFloat = 8
    static var textFont: UIFont { .preferredFont(forTextStyle: .footnote) }

    let details: String
    private let titleLabel = UILabel.chatLabel(text: String(localized: "Error"), font: .preferredFont(forTextStyle: .headline), color: .systemRed, dynamicType: true)
    private let copyButton = UIButton(configuration: .plain())
    private let textView = UITextView().with {
        $0.textColor = .label
        $0.backgroundColor = .clear
        $0.isEditable = false
        $0.isSelectable = true
        $0.textContainerInset = .zero
        $0.textContainer.lineFragmentPadding = 0
        $0.alwaysBounceVertical = false
    }
    private var revertCopyButton: DispatchWorkItem?

    init(details: String, sourceView: UIView, sourceRect: CGRect? = nil) {
        self.details = details
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .popover
        if let popover = popoverPresentationController {
            popover.delegate = self
            popover.sourceView = sourceView
            popover.sourceRect = sourceRect ?? sourceView.bounds
            popover.permittedArrowDirections = [.up, .down]
        }
        preferredContentSize = Self.contentSize(for: details, width: Self.width)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    static func contentSize(for details: String, width: CGFloat) -> CGSize {
        let bounding = NSAttributedString(string: details, attributes: [.font: textFont]).boundingRect(
            with: CGSize(width: width - padding * 2, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil,
        )
        return CGSize(width: width, height: padding * 2 + headerHeight + spacing + min(ceil(bounding.height), maximumTextHeight))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        showCopyButton(copied: false)
        copyButton.addAction(UIAction { [weak self] _ in self?.copyDetails() }, for: .touchUpInside)
        textView.text = details
        textView.font = Self.textFont
        [titleLabel, copyButton, textView].forEach(view.addSubview)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let bounds = view.bounds.inset(by: view.safeAreaInsets)
        let p = Self.padding
        let width = bounds.width - p * 2
        let buttonWidth = min(copyButton.sizeThatFits(CGSize(width: width, height: Self.headerHeight)).width, width / 2)
        copyButton.frame = CGRect(x: bounds.maxX - p - buttonWidth + 8, y: bounds.minY + p, width: buttonWidth, height: Self.headerHeight)
        titleLabel.frame = CGRect(x: bounds.minX + p, y: bounds.minY + p, width: max(0, copyButton.frame.minX - bounds.minX - p - Self.spacing), height: Self.headerHeight)
        let textTop = titleLabel.frame.maxY + Self.spacing
        textView.frame = CGRect(x: bounds.minX + p, y: textTop, width: width, height: max(0, bounds.maxY - p - textTop))
        textView.isScrollEnabled = textView.contentSize.height > textView.bounds.height + 1
    }

    private func showCopyButton(copied: Bool) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: copied ? "checkmark" : "doc.on.doc")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(font: titleLabel.font, scale: .small)
        config.buttonSize = .small
        config.contentInsets = .init(top: 4, leading: 8, bottom: 4, trailing: 8)
        copyButton.configuration = config
        copyButton.accessibilityLabel = String(localized: "Copy")
        view.setNeedsLayout()
    }

    private func copyDetails() {
        UIPasteboard.general.string = details
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showCopyButton(copied: true)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        revertCopyButton?.cancel()
        let revert = DispatchWorkItem { [weak self] in self?.showCopyButton(copied: false) }
        revertCopyButton = revert
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: revert)
    }

    func adaptivePresentationStyle(for _: UIPresentationController) -> UIModalPresentationStyle { .none }
    func adaptivePresentationStyle(for _: UIPresentationController, traitCollection _: UITraitCollection) -> UIModalPresentationStyle { .none }
}
