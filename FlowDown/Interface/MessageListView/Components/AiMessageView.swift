import ListViewKit
import Litext
import MarkdownView
import Storage
import UIKit

final class AiMessageView: MessageListRowView, AttachmentRowView {
    static let previousVersionsTopSpacing: CGFloat = 10

    private(set) lazy var markdownView = ChatMarkdownView().with {
        $0.throttleInterval = 1 / 60
        $0.defersLayoutDuringContentUpdate = true
    }
    private(set) lazy var attachmentsView = MessageAttachmentsView().with {
        $0.alignment = .leading
        $0.isHidden = true
    }
    private let previousVersionsButton = UIButton(type: .custom).with {
        $0.contentHorizontalAlignment = .leading
        $0.titleLabel?.numberOfLines = 1
        $0.titleLabel?.lineBreakMode = .byTruncatingTail
        $0.alpha = 0.5
        $0.isHidden = true
    }

    private var representedMessageID: Message.ID?
    private var attachmentsMessageID: Message.ID?
    private var representedPackage: MarkdownContent?
    private var settledPackage: MarkdownContent?
    private(set) var typesetWidth: CGFloat?
    private var hasText = true
    private var attachments: [MessageListView.Attachments.Item] = []
    private var previewDataSource: Any?
    private var finishesStreamWhenStill = false
    private var revealObservation: NSKeyValueObservation?
    private var previousVersionCount = 0
    private var representedIsStreaming = false
    var attachmentHeightLimit: CGFloat = 0 { didSet { if attachmentHeightLimit != oldValue { setNeedsLayout() } } }
    var displayScale: CGFloat = 0 { didSet { if displayScale != oldValue { setNeedsLayout() } } }
    var attachmentMenuContext: MessageAttachmentMenuContext? {
        get { attachmentsView.menuContext }
        set { attachmentsView.menuContext = newValue }
    }
    var onOpenPreviousVersions: (() -> Void)?

    override func setup() {
        attachmentsView.onPreview = { [weak self] item in
            guard let self else { return }
            AttachmentsBar.presentMessageAttachmentPreview(for: item, context: attachmentMenuContext, from: self) { [weak self] in
                if let ds = $0 { self?.previewDataSource = ds }
            }
        }
        contentView.addSubview(markdownView)
        contentView.addSubview(attachmentsView)
        contentView.addSubview(previousVersionsButton)
        previousVersionsButton.addAction(UIAction { [weak self] _ in self?.onOpenPreviousVersions?() }, for: .touchUpInside)
        revealObservation = markdownView.streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                if let self, finishesStreamWhenStill, !markdownView.streamLabel.isAnimating { finishStream() }
            }
        }
    }

    func setMarkdownPackage(_ package: MarkdownContent?, for messageID: Message.ID, isStreaming: Bool) {
        guard let package else {
            hasText = false
            markdownView.isHidden = true
            representedMessageID = messageID
            representedPackage = nil
            settledPackage = nil
            typesetWidth = nil
            representedIsStreaming = isStreaming
            finishesStreamWhenStill = false
            markdownView.isStreaming = false
            updatePreviousVersionsAppearance()
            setNeedsLayout()
            return
        }
        let wasHidden = !hasText
        hasText = true
        markdownView.isHidden = false
        let firstFill = representedMessageID != messageID || (wasHidden && !isStreaming)
        representedIsStreaming = isStreaming
        markdownView.streamIdentity = messageID
        let animates = !UIAccessibility.isReduceMotionEnabled
        // Keep streaming enabled until the final fading chunk finishes animating.
        if !isStreaming, animates, !firstFill, markdownView.isStreaming {
            finishesStreamWhenStill = true
        } else {
            finishesStreamWhenStill = false
            markdownView.isStreaming = isStreaming && animates
        }
        if package !== representedPackage {
            representedPackage = package
            typesetWidth = nil
            if firstFill {
                representedMessageID = messageID
                markdownView.setContentImmediately(package)
                settledPackage = package
            } else {
                markdownView.setContent(package)
                settledPackage = nil
            }
        }
        if finishesStreamWhenStill, !markdownView.streamLabel.isAnimating { finishStream() }
        updatePreviousVersionsAppearance()
        setNeedsLayout()
    }

    func setAttachments(_ items: [MessageListView.Attachments.Item], for messageID: Message.ID) {
        let isSameMessage = attachmentsMessageID == messageID
        attachmentsMessageID = messageID
        attachments = items
        attachmentsView.isHidden = items.isEmpty
        attachmentsView.show(items, animated: isSameMessage)
        setNeedsLayout()
    }

    static func attachmentSectionHeight(
        for items: [MessageListView.Attachments.Item], hasText: Bool, width: CGFloat,
        attachmentHeightLimit: CGFloat, displayScale: CGFloat,
    ) -> (height: CGFloat, gap: CGFloat) {
        guard !items.isEmpty else { return (0, 0) }
        let height = MessageAttachmentsView.height(
            for: items, width: width, maximumPreviewHeight: attachmentHeightLimit, displayScale: displayScale,
        )
        return (height, hasText && height > 0 ? MessageListView.rowSpacing : 0)
    }

    func setPreviousVersionCount(_ count: Int, isStreaming: Bool) {
        previousVersionCount = count
        representedIsStreaming = isStreaming
        updatePreviousVersionsAppearance()
        setNeedsLayout()
    }

    static func previousVersionsTitle(count: Int) -> String { String(localized: "View previous versions (\(count))") }

    static func previousVersionsFooterHeight(count: Int, isStreaming: Bool, font: UIFont) -> CGFloat {
        count > 0 && !isStreaming ? previousVersionsTopSpacing + ceil(font.lineHeight) : 0
    }

    private var showsPreviousVersionsFooter: Bool {
        previousVersionCount > 0 && !representedIsStreaming && !finishesStreamWhenStill
    }

    private func updatePreviousVersionsAppearance() {
        previousVersionsButton.isHidden = !showsPreviousVersionsFooter
        guard showsPreviousVersionsFooter else { return }
        let title = Self.previousVersionsTitle(count: previousVersionCount)
        previousVersionsButton.setAttributedTitle(NSAttributedString(string: title, attributes: [
            .font: theme.fonts.body, .foregroundColor: theme.colors.body, .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]), for: .normal)
        previousVersionsButton.accessibilityLabel = title
    }

    override func themeDidUpdate() { updatePreviousVersionsAppearance() }

    override func prepareForReuse() {
        super.prepareForReuse()
        onOpenPreviousVersions = nil
        representedMessageID = nil
        attachmentsMessageID = nil
        representedPackage = nil
        settledPackage = nil
        typesetWidth = nil
        hasText = true
        markdownView.isHidden = false
        attachments = []
        attachmentsView.menuContext = nil
        attachmentsView.show([], animated: false)
        attachmentsView.isHidden = true
        previewDataSource = nil
        previousVersionCount = 0
        representedIsStreaming = false
        previousVersionsButton.isHidden = true
    }

    // Reposition tiles (>4096pt) when list layout shifts rows without a scroll event.
    func updateTilesAfterListLayout() {
        let label = markdownView.textLabelView
        if let tiles = label.tiledDrawing, label.bounds.height > tiles.threshold { label.setNeedsLayout() }
    }

    func contentHeight(showing package: MarkdownContent, width: CGFloat) -> CGFloat? {
        guard settledPackage === package, !markdownView.isStreaming, !finishesStreamWhenStill else { return nil }
        typesetWidth = width
        return markdownView.boundingSize(for: width).height
    }

    // A reply has no bubble: its card covers the lines shown and any attached images below them, padded on every side.
    override func contextMenuPreviewContent(showingAtMost height: CGFloat) -> MessageContextMenuPreview.Content {
        let attachmentFrames = attachmentsView.isHidden ? [] : attachmentsView.contentFrames.map {
            attachmentsView.convert($0, to: contentView)
        }
        guard hasText, !markdownView.isHidden else {
            let rect = attachmentFrames.reduce(CGRect.null) { $0.union($1) }
            guard !rect.isNull else { return super.contextMenuPreviewContent(showingAtMost: height) }
            return .init(
                rect: rect, padding: MessageContextMenuPreview.contentPadding,
                blocks: attachmentFrames.map { $0.minY ... $0.maxY },
            )
        }
        let frame = markdownView.frame
        let label = markdownView.textLabelView
        let others = markdownView.subviews.filter { $0 !== label && !$0.isHidden && $0.alpha > 0.01 }
        // Code blocks and tables; the thin bars beside quotes are not blocks.
        let blockViews = others.filter { $0.frame.width > Self.quoteBarWidthLimit }
        var used = CGRect.null
        var lines: [ClosedRange<CGFloat>] = []
        for line in label.layoutLines {
            let rect = label.convert(label.viewRect(fromLayoutRect: line.rect), to: markdownView)
            if rect.minY >= height { break }
            used = used.union(rect)
            // The line a code block or table sits on spans the whole block; the block's own lines stand in for it.
            guard !blockViews.contains(where: { $0.frame.minY < rect.maxY && rect.minY < $0.frame.maxY }) else { continue }
            lines.append(rect.minY ... rect.maxY)
        }
        for view in others where view.frame.minY < height {
            used = used.union(view.frame)
        }
        for view in blockViews where view.frame.minY < height {
            view.walkDescendants {
                if let text = $0 as? TextLabelView, !text.isHidden { lines += text.lineSpans(in: markdownView) }
                return false
            }
        }
        let minX = used.isNull ? 0 : max(0, used.minX.rounded(.down))
        let maxX = used.isNull ? frame.width : min(frame.width, used.maxX.rounded(.up))
        let textRect = maxX > minX ? CGRect(x: frame.minX + minX, y: frame.minY, width: maxX - minX, height: frame.height) : frame
        let shift = { (span: ClosedRange<CGFloat>) in (span.lowerBound + frame.minY) ... (span.upperBound + frame.minY) }
        let rect = ([textRect] + attachmentFrames).reduce(CGRect.null) { $0.union($1) }
        let blocks = blockViews.map { shift($0.frame.minY ... $0.frame.maxY) } + attachmentFrames.map { $0.minY ... $0.maxY }
        return .init(
            rect: rect, padding: MessageContextMenuPreview.contentPadding,
            textFrame: attachmentFrames.isEmpty ? nil : textRect,
            lines: lines.map(shift), blocks: blocks,
        )
    }

    private static let quoteBarWidthLimit: CGFloat = 8

    // Only the reply and its attachments; the previous-versions link under them stays out of the card.
    override func drawContextMenuPreviewContent(in context: CGContext) {
        for view in [markdownView, attachmentsView] as [UIView] where !view.isHidden && !view.frame.isEmpty {
            context.saveGState()
            context.translateBy(x: view.frame.minX, y: view.frame.minY)
            view.layer.render(in: context)
            context.restoreGState()
        }
    }

    private func finishStream() {
        finishesStreamWhenStill = false
        markdownView.isStreaming = false
        updatePreviousVersionsAppearance()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let footerLineHeight = showsPreviousVersionsFooter ? ceil(theme.fonts.body.lineHeight) : 0
        let footerHeight = showsPreviousVersionsFooter ? Self.previousVersionsTopSpacing + footerLineHeight : 0
        attachmentsView.previewHeightLimit = attachmentHeightLimit
        attachmentsView.displayScale = displayScale
        let att = Self.attachmentSectionHeight(
            for: attachments, hasText: hasText, width: width,
            attachmentHeightLimit: attachmentHeightLimit, displayScale: displayScale,
        )
        let attHeight = ceil(att.height)
        let markdownHeight: CGFloat
        if hasText {
            markdownHeight = max(0, contentView.bounds.height - footerHeight - attHeight - att.gap)
            markdownView.frame = CGRect(x: 0, y: 0, width: width, height: markdownHeight)
        } else {
            markdownHeight = 0
            markdownView.frame = .zero
        }
        let attY = markdownHeight + att.gap
        if attHeight > 0 {
            attachmentsView.frame = contentView.directionalFrame(CGRect(x: 0, y: attY, width: width, height: attHeight))
        } else {
            attachmentsView.frame = .zero
        }
        if showsPreviousVersionsFooter {
            let buttonWidth = min(width, max(ceil(previousVersionsButton.intrinsicContentSize.width), 44))
            let footerY = attY + attHeight + Self.previousVersionsTopSpacing
            previousVersionsButton.frame = contentView.directionalFrame(CGRect(x: 0, y: footerY, width: buttonWidth, height: footerLineHeight))
        } else {
            previousVersionsButton.frame = .zero
        }
        markdownView.trackedScrollView = nearestScrollView
    }
}

final class ToolAttachmentsView: MessageListRowView, AttachmentRowView {
    private(set) lazy var attachmentsView = MessageAttachmentsView().with {
        $0.alignment = .leading
    }
    private var items: [MessageListView.Attachments.Item] = []
    private var shownID: String?
    private var previewDataSource: Any?

    var attachmentHeightLimit: CGFloat = 0 { didSet { if attachmentHeightLimit != oldValue { setNeedsLayout() } } }
    var displayScale: CGFloat = 0 { didSet { if displayScale != oldValue { setNeedsLayout() } } }
    var attachmentMenuContext: MessageAttachmentMenuContext? {
        get { attachmentsView.menuContext }
        set { attachmentsView.menuContext = newValue }
    }

    override func setup() {
        attachmentsView.onPreview = { [weak self] item in
            guard let self else { return }
            AttachmentsBar.presentMessageAttachmentPreview(for: item, context: attachmentMenuContext, from: self, runsPage: true) { [weak self] in
                if let ds = $0 { self?.previewDataSource = ds }
            }
        }
        contentView.addSubview(attachmentsView)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        items = []
        attachmentsView.menuContext = nil
        attachmentsView.show([], animated: false)
        previewDataSource = nil
    }

    func show(_ attachments: MessageListView.Attachments, for messageID: Message.ID) {
        let isSameMessage = shownID == messageID
        shownID = messageID
        items = attachments.items
        attachmentsView.show(attachments.items, animated: isSameMessage)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachmentsView.previewHeightLimit = attachmentHeightLimit
        attachmentsView.displayScale = displayScale
        let height = ceil(MessageAttachmentsView.height(
            for: items, width: contentView.bounds.width,
            maximumPreviewHeight: attachmentHeightLimit, displayScale: displayScale,
        ))
        attachmentsView.frame = contentView.directionalFrame(CGRect(x: 0, y: 0, width: contentView.bounds.width, height: height))
    }

    override func contextMenuPreviewContent(showingAtMost height: CGFloat) -> MessageContextMenuPreview.Content {
        let frames = attachmentsView.contentFrames.map { attachmentsView.convert($0, to: contentView) }
        let rect = frames.reduce(CGRect.null) { $0.union($1) }
        guard !rect.isNull else { return super.contextMenuPreviewContent(showingAtMost: height) }
        return .init(
            rect: rect, padding: MessageContextMenuPreview.contentPadding,
            blocks: frames.map { $0.minY ... $0.maxY },
        )
    }

    override func drawContextMenuPreviewContent(in context: CGContext) {
        guard !attachmentsView.isHidden, !attachmentsView.frame.isEmpty else { return }
        context.saveGState()
        context.translateBy(x: attachmentsView.frame.minX, y: attachmentsView.frame.minY)
        attachmentsView.layer.render(in: context)
        context.restoreGState()
    }

    static func height(
        for attachments: MessageListView.Attachments, containerWidth: CGFloat,
        attachmentHeightLimit: CGFloat, displayScale: CGFloat,
    ) -> CGFloat {
        ceil(MessageAttachmentsView.height(
            for: attachments.items, width: containerWidth,
            maximumPreviewHeight: attachmentHeightLimit, displayScale: displayScale,
        ))
    }
}
