import ListViewKit
import MarkdownView
import Storage
import UIKit

final class AiMessageView: MessageListRowView {
    static let previousVersionsTopSpacing: CGFloat = 10

    private(set) lazy var markdownView = ChatMarkdownView().with {
        $0.throttleInterval = 1 / 60
        $0.defersLayoutDuringContentUpdate = true
    }
    private let previousVersionsButton = UIButton(type: .custom).with {
        $0.contentHorizontalAlignment = .leading
        $0.titleLabel?.numberOfLines = 1
        $0.titleLabel?.lineBreakMode = .byTruncatingTail
        $0.alpha = 0.5
        $0.isHidden = true
    }

    private var representedMessageID: Message.ID?
    private var representedPackage: MarkdownContent?
    private var settledPackage: MarkdownContent?
    private(set) var typesetWidth: CGFloat?
    private var finishesStreamWhenStill = false
    private var revealObservation: NSKeyValueObservation?
    private var previousVersionCount = 0
    private var representedIsStreaming = false
    var onOpenPreviousVersions: (() -> Void)?

    override func setup() {
        contentView.addSubview(markdownView)
        contentView.addSubview(previousVersionsButton)
        previousVersionsButton.addAction(UIAction { [weak self] _ in self?.onOpenPreviousVersions?() }, for: .touchUpInside)
        revealObservation = markdownView.streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                if let self, finishesStreamWhenStill, !markdownView.streamLabel.isAnimating { finishStream() }
            }
        }
    }

    func setMarkdownPackage(_ package: MarkdownContent, for messageID: Message.ID, isStreaming: Bool) {
        let firstFill = representedMessageID != messageID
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

    // A reply has no bubble: lift the text as wide as the lines shown actually run, on a padded backing.
    override func contextMenuPreviewShape(showingAtMost height: CGFloat) -> MessageContextMenuPreview.Shape {
        let frame = markdownView.frame
        let label = markdownView.textLabelView
        var used = CGRect.null
        for line in label.layoutLines {
            let rect = label.convert(label.viewRect(fromLayoutRect: line.rect), to: markdownView)
            if rect.minY >= height { break }
            used = used.union(rect)
        }
        for view in markdownView.subviews where view !== label && !view.isHidden && view.alpha > 0.01 && view.frame.minY < height {
            used = used.union(view.frame)
        }
        let minX = used.isNull ? 0 : max(0, used.minX.rounded(.down))
        let maxX = used.isNull ? frame.width : min(frame.width, used.maxX.rounded(.up))
        let rect = maxX > minX ? CGRect(x: frame.minX + minX, y: frame.minY, width: maxX - minX, height: frame.height) : frame
        return .init(rect: rect, cornerRadius: MessageContextMenuPreview.cornerRadius, padding: MessageContextMenuPreview.contentPadding)
    }

    private func finishStream() {
        finishesStreamWhenStill = false
        markdownView.isStreaming = false
        updatePreviousVersionsAppearance()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if showsPreviousVersionsFooter {
            let lineHeight = ceil(theme.fonts.body.lineHeight)
            let markdownHeight = max(0, contentView.bounds.height - Self.previousVersionsTopSpacing - lineHeight)
            markdownView.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: markdownHeight)
            let buttonWidth = min(contentView.bounds.width, max(ceil(previousVersionsButton.intrinsicContentSize.width), 44))
            previousVersionsButton.frame = CGRect(x: 0, y: markdownHeight + Self.previousVersionsTopSpacing, width: buttonWidth, height: lineHeight)
        } else {
            markdownView.frame = contentView.bounds
            previousVersionsButton.frame = .zero
        }
        markdownView.trackedScrollView = nearestScrollView
    }
}
