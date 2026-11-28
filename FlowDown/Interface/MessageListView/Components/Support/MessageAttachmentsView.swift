import UIKit

/// A user message's attachments, against the row's trailing edge: images in
/// one album, then the text and audio files in a read-only attachments bar,
/// the same cells the input box shows. Mirrored right to left.
final class MessageAttachmentsView: UIView {
    typealias Item = MessageListView.Attachments.Item

    var onPreview: ((Item) -> Void)?

    var previewHeightLimit: CGFloat = 0 {
        didSet {
            if previewHeightLimit != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// The screen's, as `height(for:…)` was given it.
    var displayScale: CGFloat = 0 {
        didSet {
            if displayScale != oldValue {
                setNeedsLayout()
            }
        }
    }

    static let spacing: CGFloat = MessageListView.rowSpacing

    private let grid = MessageImageGrid()
    private let filesBar = AttachmentsBar()
    private var items: [Item] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(grid)
        grid.onPreview = { [weak self] item in self?.onPreview?(item) }
        // Read-only and flush with the edges: a tap opens the bar's own
        // read-only preview, as no editor holds this bar.
        filesBar.translatesAutoresizingMaskIntoConstraints = true
        filesBar.inset = .zero
        filesBar.collectionViewLayout.sectionInset = .zero
        filesBar.isDeletable = false
        filesBar.collectionView.alwaysBounceHorizontal = false
        filesBar.isHidden = true
        addSubview(filesBar)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    /// `animated` is the row's to say: a message gaining attachments
    /// cross-fades, a row taking another message out of the pool does not.
    func show(_ items: [Item], animated: Bool) {
        // Compared without the image bytes, which the list hands over again
        // on every update.
        guard self.items.map(Self.signature) != items.map(Self.signature) else { return }
        self.items = items
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: self, duration: 0.18, options: [.transitionCrossDissolve, .allowAnimatedContent]) {
                // Only the cross-fade: new tiles and files start at their
                // places rather than growing out of the corner.
                UIView.performWithoutAnimation {
                    self.updateContent()
                    self.layoutIfNeeded()
                }
            }
        } else {
            UIView.performWithoutAnimation(updateContent)
        }
    }

    private func updateContent() {
        grid.show(Self.images(in: items))
        let files = Self.files(in: items)
        filesBar.deleteAllItems()
        files.forEach(filesBar.insert(item:))
        filesBar.isHidden = files.isEmpty
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        grid.maximumSize = CGSize(width: bounds.width, height: previewHeightLimit)
        grid.displayScale = displayScale
        let size = MessageImageGrid.size(
            for: Self.images(in: items),
            width: bounds.width,
            maximumHeight: previewHeightLimit,
            displayScale: displayScale,
        )
        grid.frame = directionalFrame(
            CGRect(x: bounds.width - size.width, y: 0, width: size.width, height: size.height),
        )
        guard !filesBar.isHidden else { return }
        let y = size.height > 0 ? size.height + Self.spacing : 0
        // The bar's ideal width counts a gap after every cell.
        let width = min(bounds.width, max(0, filesBar.idealSize().width - filesBar.itemSpacing))
        filesBar.frame = directionalFrame(
            CGRect(x: bounds.width - width, y: y, width: width, height: AttachmentsBar.itemHeight),
        )
    }

    static func height(
        for items: [Item],
        width: CGFloat,
        maximumPreviewHeight: CGFloat,
        displayScale: CGFloat,
    ) -> CGFloat {
        var height = MessageImageGrid.size(
            for: images(in: items),
            width: width,
            maximumHeight: maximumPreviewHeight,
            displayScale: displayScale,
        ).height
        if !files(in: items).isEmpty {
            if height > 0 {
                height += spacing
            }
            height += AttachmentsBar.itemHeight
        }
        return height
    }

    private static func signature(_ item: Item) -> [String] {
        [item.id.uuidString, item.name, item.textRepresentation]
    }

    private static func images(in items: [Item]) -> [Item] {
        items.filter { MessageAttachmentPreviews.shared.image(for: $0) != nil }
    }

    private static func files(in items: [Item]) -> [Item] {
        items.filter { MessageAttachmentPreviews.shared.image(for: $0) == nil }
    }
}
