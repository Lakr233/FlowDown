import ListViewKit
import Litext
import MarkdownView
import UIKit

final class UserMessageView: MessageListRowView, AttachmentRowView, TextLabelViewDelegate {
    static let contentPadding: CGFloat = 20
    static let textPadding: CGFloat = 12
    static let maximumIdealWidth: CGFloat = 800
    private static let sizingLabel = TextLabelView()

    private let bubble = MessageAccentGradientView().with {
        $0.layer.cornerRadius = 12
        $0.layer.cornerCurve = .continuous
        $0.clipsToBounds = true
        $0.isHidden = true
    }
    private let textView = TextLabelView().with {
        $0.isSelectable = true
        $0.backgroundColor = .clear
        $0.isAccessibilityElement = true
    }
    private let attachmentsView = MessageAttachmentsView()
    private var text = ""
    private var textStyle: (text: String, font: UIFont, color: UIColor)?
    private var attachments: [MessageListView.Attachments.Item] = []
    private var shownID: String?
    private var previewDataSource: Any?

    var attachmentHeightLimit: CGFloat = 0 { didSet { if attachmentHeightLimit != oldValue { setNeedsLayout() } } }
    var displayScale: CGFloat = 0 { didSet { if displayScale != oldValue { setNeedsLayout() } } }
    var attachmentMenuContext: MessageAttachmentMenuContext? {
        get { attachmentsView.menuContext }
        set { attachmentsView.menuContext = newValue }
    }

    override func setup() {
        textView.delegate = self
        attachmentsView.onPreview = { [weak self] item in
            guard let self else { return }
            AttachmentsBar.presentMessageAttachmentPreview(for: item, context: attachmentMenuContext, from: self) { [weak self] in
                if let ds = $0 { self?.previewDataSource = ds }
            }
        }
        [bubble, textView, attachmentsView].forEach(contentView.addSubview)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        attachments = []
        attachmentsView.menuContext = nil
        attachmentsView.show([], animated: false)
    }

    func show(_ message: MessageListView.MessageRepresentation, attachments: MessageListView.Attachments) {
        let isSameMessage = shownID == message.id
        shownID = message.id
        text = message.content
        updateText()
        self.attachments = attachments.items
        attachmentsView.show(attachments.items, animated: isSameMessage)
        bubble.isHidden = text.isEmpty
        setNeedsLayout()
    }

    override func themeDidUpdate() { updateText() }

    private func updateText() {
        guard textStyle?.text != text || textStyle?.font != theme.fonts.body || textStyle?.color != theme.colors.body else { return }
        textStyle = (text, theme.fonts.body, theme.colors.body)
        textView.attributedText = Self.attributedText(text, theme: theme)
        textView.accessibilityLabel = text
        setNeedsLayout()
    }

    private static func measure(
        textSize: CGSize?, attachments: [MessageListView.Attachments.Item],
        available: CGFloat, attachmentHeightLimit: CGFloat, displayScale: CGFloat,
    ) -> (attachmentWidth: CGFloat, attachmentHeight: CGFloat, bubbleWidth: CGFloat, textHeight: CGFloat, gap: CGFloat) {
        let attachmentWidth = available + textPadding * 2
        let attachmentHeight = MessageAttachmentsView.height(
            for: attachments, width: attachmentWidth, maximumPreviewHeight: attachmentHeightLimit, displayScale: displayScale,
        )
        let bubbleWidth = (textSize.map { ceil($0.width) } ?? available) + textPadding * 2
        let textHeight = textSize.map { ceil($0.height) + textPadding * 2 } ?? 0
        return (attachmentWidth, attachmentHeight, bubbleWidth, textHeight, textHeight > 0 && attachmentHeight > 0 ? MessageListView.rowSpacing : 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let available = Self.availableTextWidth(for: bounds.width)
        let textSize = text.isEmpty ? nil : textView.sizeThatFits(CGSize(width: available, height: 0))
        attachmentsView.previewHeightLimit = attachmentHeightLimit
        attachmentsView.displayScale = displayScale
        let m = Self.measure(textSize: textSize, attachments: attachments, available: available, attachmentHeightLimit: attachmentHeightLimit, displayScale: displayScale)
        attachmentsView.frame = contentView.directionalFrame(CGRect(x: bounds.width - m.attachmentWidth, y: 0, width: m.attachmentWidth, height: m.attachmentHeight))
        bubble.frame = contentView.directionalFrame(CGRect(x: bounds.width - m.bubbleWidth, y: m.attachmentHeight + m.gap, width: m.bubbleWidth, height: m.textHeight))
        textView.frame = bubble.frame.insetBy(dx: Self.textPadding, dy: Self.textPadding)
    }

    // The bubble on a card of its own shape; with attachments, the photos and file chips above it share one padded card.
    override func contextMenuPreviewContent(showingAtMost height: CGFloat) -> MessageContextMenuPreview.Content {
        let attachments = attachmentsView.contentFrames.map { attachmentsView.convert($0, to: contentView) }
        let bubbleFrame = bubble.isHidden ? nil : bubble.frame
        let rect = (attachments + [bubbleFrame].compactMap { $0 }).reduce(CGRect.null) { $0.union($1) }
        guard !rect.isNull else { return super.contextMenuPreviewContent(showingAtMost: height) }
        var lines = bubble.isHidden ? [] : textView.lineSpans(in: contentView)
        // The top of the bubble never shows without its first line.
        if let bubbleFrame, let first = lines.first { lines.append(bubbleFrame.minY ... first.upperBound) }
        let padding = attachments.isEmpty ? 0 : MessageContextMenuPreview.contentPadding
        return .init(
            rect: rect, padding: padding, cornerRadius: bubble.layer.cornerRadius + padding, bubble: bubbleFrame,
            textFrame: bubbleFrame == nil ? nil : textView.frame, lines: lines, blocks: attachments.map { $0.minY ... $0.maxY },
        )
    }

    // The card draws the bubble itself, so it can close it under the ellipsis when the text is cut.
    override func drawContextMenuPreviewContent(in context: CGContext) {
        for view in [attachmentsView, textView] as [UIView] where !view.isHidden {
            context.saveGState()
            context.translateBy(x: view.frame.minX, y: view.frame.minY)
            view.layer.render(in: context)
            context.restoreGState()
        }
    }

    static func height(
        for message: MessageListView.MessageRepresentation, attachments: MessageListView.Attachments,
        containerWidth: CGFloat, theme: MarkdownTheme, attachmentHeightLimit: CGFloat, displayScale: CGFloat,
    ) -> CGFloat {
        let available = availableTextWidth(for: containerWidth)
        var size: CGSize?
        if !message.content.isEmpty {
            // Measure with Litext so fallback-font line heights match CoreText rendering.
            sizingLabel.attributedText = attributedText(message.content, theme: theme)
            size = sizingLabel.sizeThatFits(CGSize(width: available, height: 0))
        }
        let m = measure(textSize: size, attachments: attachments.items, available: available, attachmentHeightLimit: attachmentHeightLimit, displayScale: displayScale)
        return m.textHeight + m.attachmentHeight + m.gap
    }

    static func availableTextWidth(for width: CGFloat) -> CGFloat {
        max(1, min(maximumIdealWidth, width - contentPadding * 2) - textPadding * 2)
    }

    private static func attributedText(_ text: String, theme: MarkdownTheme) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: theme.fonts.body, .foregroundColor: theme.colors.body])
    }

    func textLabelView(_ label: TextLabelView, editMenuForSelection selection: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
    }
}
