import CoreGraphics
import ImageIO
import UIKit

@MainActor
final class MessageAttachmentPreviews {
    typealias Item = MessageListView.Attachments.Item
    static let shared = MessageAttachmentPreviews()

    private final class Result: NSObject {
        let image: UIImage?
        let pixelSize: CGSize?
        init(_ image: UIImage?, pixelSize: CGSize? = nil) {
            self.image = image
            self.pixelSize = pixelSize
        }
    }

    private let cache = NSCache<NSUUID, Result>().with {
        $0.countLimit = 128
        $0.totalCostLimit = 32 * 1024 * 1024
    }

    private init() {}
    func image(for item: Item) -> UIImage? { result(for: item).image }
    func pixelSize(for item: Item) -> CGSize? { result(for: item).pixelSize }

    func metrics(for items: [Item]) -> (aspectRatios: [CGFloat], pixelSizes: [CGSize?]) {
        var ratios: [CGFloat] = []
        var sizes: [CGSize?] = []
        for item in items {
            let entry = result(for: item)
            ratios.append(entry.image.map { $0.size.width / max($0.size.height, 1) } ?? 1)
            sizes.append(entry.pixelSize)
        }
        return (ratios, sizes)
    }

    private func result(for item: Item) -> Result {
        if let cached = cache.object(forKey: item.id as NSUUID) { return cached }
        let decoded = Self.decode(item)
        cache.setObject(decoded, forKey: item.id as NSUUID, cost: decoded.image?.cgImage.map { $0.bytesPerRow * $0.height } ?? 1)
        return decoded
    }

    private static func decode(_ item: Item) -> Result {
        guard item.type == .image else { return Result(nil) }
        for data in [item.imageRepresentation, item.previewImage] where !data.isEmpty {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 1080,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                  ] as CFDictionary) else { continue }
            return Result(UIImage(cgImage: thumbnail), pixelSize: uprightPixelSize(source))
        }
        return Result(nil)
    }

    private static func uprightPixelSize(_ source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5 ... 8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
}

/// One picture of a message; a tap opens it. Not a button: the message list leaves its rows their touches while it scrolls
/// (`cancelsTouchesInView`), so a button opened the picture when the finger that had scrolled the list was lifted. The list's
/// pan does stop a tap gesture.
final class MessageImageTile: UIImageView {
    private let onTap: () -> Void

    init(image: UIImage?, name: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(image: image)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        isUserInteractionEnabled = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = name
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    @objc private func open() { onTap() }

    override func accessibilityActivate() -> Bool {
        onTap()
        return true
    }
}

final class MessageImageGrid: UIView {
    typealias Item = MessageListView.Attachments.Item
    private static let contentInset: CGFloat = 1
    private static let maximumCornerRadius: CGFloat = 12
    private static let maximumWidth: CGFloat = 540

    var onPreview: ((Item) -> Void)?
    var menuContext: MessageAttachmentMenuContext? {
        didSet {
            if oldValue == nil, menuContext == nil { return }
            if let menuContext,
               oldValue?.hasSameScope(as: menuContext) == true,
               tileInteractions.count == tiles.count
            {
                for interaction in tileInteractions {
                    interaction.context = menuContext
                }
                return
            }
            updateTileInteractions()
        }
    }
    var maximumSize: CGSize = .zero { didSet { if maximumSize != oldValue { setNeedsLayout() } } }
    var displayScale: CGFloat = 0 { didSet { if displayScale != oldValue { setNeedsLayout() } } }
    private var items: [Item] = []
    private(set) var tiles: [MessageImageTile] = []
    private(set) var tileInteractions: [MessageAttachmentTileInteraction] = []
    private var aspectRatios: [CGFloat] = []
    private var pixelSizes: [CGSize?] = []
    private let background = MessageAccentGradientView()
    private let content = UIView().with {
        $0.layer.cornerCurve = .continuous
        $0.clipsToBounds = true
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        clipsToBounds = true
        [background, content].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func show(_ images: [Item]) {
        guard images.map(\.id) != items.map(\.id) else {
            let interactionsMatch = (menuContext == nil && tileInteractions.isEmpty)
                || (menuContext != nil && tileInteractions.count == tiles.count)
            if !interactionsMatch {
                updateTileInteractions()
            }
            return
        }
        items = images
        detachTileInteractions()
        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        let previews = MessageAttachmentPreviews.shared
        (aspectRatios, pixelSizes) = previews.metrics(for: images)
        for item in images {
            let tile = MessageImageTile(image: previews.image(for: item), name: item.name) { [weak self] in self?.onPreview?(item) }
            content.addSubview(tile)
            tiles.append(tile)
        }
        updateTileInteractions()
        setNeedsLayout()
    }

    private func detachTileInteractions() {
        for (tile, interaction) in zip(tiles, tileInteractions) {
            interaction.detach(from: tile)
        }
        tileInteractions.removeAll()
    }

    private func updateTileInteractions() {
        detachTileInteractions()
        guard let menuContext else { return }
        for (tile, item) in zip(tiles, items) {
            let interaction = MessageAttachmentTileInteraction(
                tileView: tile,
                item: item,
                context: menuContext,
                onPreview: { [weak self] previewItem in
                    self?.onPreview?(previewItem)
                },
            )
            interaction.attach(to: tile)
            tileInteractions.append(interaction)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = Self.cornerRadius(for: bounds.size)
        layer.cornerRadius = radius
        content.layer.cornerRadius = max(0, radius - Self.contentInset)
        background.frame = bounds
        content.frame = bounds.insetBy(dx: Self.contentInset, dy: Self.contentInset)
        let frames = Self.contentFrames(aspectRatios: aspectRatios, pixelSizes: pixelSizes, displayScale: displayScale, width: maximumSize.width, maximumHeight: maximumSize.height)
        for (tile, frame) in zip(tiles, frames) { tile.frame = content.directionalFrame(frame) }
    }

    static func cornerRadius(for size: CGSize) -> CGFloat { min(maximumCornerRadius, min(size.width, size.height) / 4) }

    static func size(for images: [Item], width: CGFloat, maximumHeight: CGFloat, displayScale: CGFloat) -> CGSize {
        let m = MessageAttachmentPreviews.shared.metrics(for: images)
        let frames = contentFrames(aspectRatios: m.aspectRatios, pixelSizes: m.pixelSizes, displayScale: displayScale, width: width, maximumHeight: maximumHeight)
        guard !frames.isEmpty else { return .zero }
        return CGSize(width: (frames.map(\.maxX).max() ?? 0) + contentInset * 2, height: (frames.map(\.maxY).max() ?? 0) + contentInset * 2)
    }

    private static func contentFrames(aspectRatios: [CGFloat], pixelSizes: [CGSize?], displayScale: CGFloat, width: CGFloat, maximumHeight: CGFloat) -> [CGRect] {
        MessageImageLayout.frames(
            aspectRatios: aspectRatios,
            naturalSizes: pixelSizes.map { $0.flatMap { displayScale > 0 ? CGSize(width: $0.width / displayScale, height: $0.height / displayScale) : nil } },
            width: max(0, min(maximumWidth, width) - contentInset * 2), maximumHeight: max(0, maximumHeight - contentInset * 2),
        )
    }
}

final class MessageAttachmentsView: UIView {
    enum Alignment { case leading, trailing }
    typealias Item = MessageListView.Attachments.Item
    static let spacing: CGFloat = MessageListView.rowSpacing

    var alignment: Alignment = .trailing { didSet { if alignment != oldValue { setNeedsLayout() } } }
    var onPreview: ((Item) -> Void)?
    var menuContext: MessageAttachmentMenuContext? {
        didSet {
            if oldValue == nil, menuContext == nil { return }
            grid.menuContext = menuContext
            if let menuContext, oldValue?.hasSameScope(as: menuContext) == true {
                fileMenuCoordinator.updateContext(menuContext) { [weak self] item in
                    self?.open(item)
                }
            } else {
                fileMenuCoordinator.configure(bar: filesBar, context: menuContext) { [weak self] item in
                    self?.open(item)
                }
            }
        }
    }
    var previewHeightLimit: CGFloat = 0 { didSet { if previewHeightLimit != oldValue { setNeedsLayout() } } }
    var displayScale: CGFloat = 0 { didSet { if displayScale != oldValue { setNeedsLayout() } } }
    private let grid = MessageImageGrid()
    private let fileMenuCoordinator = MessageAttachmentsFileBarMenuCoordinator()
    let filesBar = AttachmentsBar().with {
        $0.translatesAutoresizingMaskIntoConstraints = true
        $0.inset = .zero
        $0.collectionViewLayout.sectionInset = .zero
        $0.isDeletable = false
        $0.collectionView.alwaysBounceHorizontal = false
        $0.opensItemsByTapGesture()
        $0.isHidden = true
    }
    private var items: [Item] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        grid.onPreview = { [weak self] in self?.open($0) }
        filesBar.onOpen = { [weak self] in self?.open($0) }
        [grid, filesBar].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private func open(_ item: Item) {
        if let menuContext {
            menuContext.withFile(of: item) { [weak self] in self?.onPreview?($0) }
        } else {
            onPreview?(item)
        }
    }

    func show(_ items: [Item], animated: Bool) {
        guard self.items.map(Self.signature) != items.map(Self.signature) else { return }
        self.items = items
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: self, duration: 0.18, options: [.transitionCrossDissolve, .allowAnimatedContent]) {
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
        let (images, files) = Self.partition(items)
        grid.show(images)
        filesBar.deleteAllItems()
        files.forEach(filesBar.insert(item:))
        filesBar.isHidden = files.isEmpty
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let (images, _) = Self.partition(items)
        grid.maximumSize = CGSize(width: bounds.width, height: previewHeightLimit)
        grid.displayScale = displayScale
        let size = MessageImageGrid.size(for: images, width: bounds.width, maximumHeight: previewHeightLimit, displayScale: displayScale)
        let gridX = alignment == .leading ? 0 : bounds.width - size.width
        grid.frame = directionalFrame(CGRect(x: gridX, y: 0, width: size.width, height: size.height))
        guard !filesBar.isHidden else {
            filesBar.frame = .zero
            return
        }
        let y = size.height > 0 ? size.height + Self.spacing : 0
        let width = min(bounds.width, max(0, filesBar.idealSize().width - filesBar.itemSpacing))
        let filesX = alignment == .leading ? 0 : bounds.width - width
        filesBar.frame = directionalFrame(CGRect(x: filesX, y: y, width: width, height: AttachmentsBar.itemHeight))
    }

    /// The photo grid and each file chip as drawn, in this view's coordinates.
    var contentFrames: [CGRect] {
        var frames: [CGRect] = []
        if !grid.frame.isEmpty { frames.append(grid.frame) }
        guard !filesBar.isHidden, !filesBar.frame.isEmpty else { return frames }
        let chips = filesBar.collectionView.visibleCells
            .map { $0.convert($0.bounds, to: self).intersection(filesBar.frame) }
            .filter { !$0.isNull && !$0.isEmpty }
            .sorted { $0.minX < $1.minX }
        return frames + (chips.isEmpty ? [filesBar.frame] : chips)
    }

    static func height(for items: [Item], width: CGFloat, maximumPreviewHeight: CGFloat, displayScale: CGFloat) -> CGFloat {
        let (images, files) = partition(items)
        var height = MessageImageGrid.size(for: images, width: width, maximumHeight: maximumPreviewHeight, displayScale: displayScale).height
        if !files.isEmpty { height += (height > 0 ? spacing : 0) + AttachmentsBar.itemHeight }
        return height
    }

    private static func signature(_ item: Item) -> [String] { [item.id.uuidString, item.name, item.textRepresentation] }
    private static func partition(_ items: [Item]) -> (images: [Item], files: [Item]) {
        var images: [Item] = []
        var files: [Item] = []
        for item in items {
            if MessageAttachmentPreviews.shared.image(for: item) != nil { images.append(item) } else { files.append(item) }
        }
        return (images, files)
    }
}

enum MessageImageLayout {
    static let spacing: CGFloat = 2
    static let minimumSide: CGFloat = 32

    static func frames(aspectRatios: [CGFloat], naturalSizes: [CGSize?], width: CGFloat, maximumHeight: CGFloat = .greatestFiniteMagnitude) -> [CGRect] {
        let full = frames(aspectRatios: aspectRatios, width: width, maximumHeight: maximumHeight)
        guard !full.isEmpty, naturalSizes.count == full.count else { return full }
        var leastEnlargement = CGFloat.infinity
        var shortestSide = CGFloat.infinity
        for (frame, natural) in zip(full, naturalSizes) {
            guard let natural, natural.width.isFinite, natural.height.isFinite, natural.width > 0, natural.height > 0 else { return full }
            leastEnlargement = min(leastEnlargement, max(frame.width / natural.width, frame.height / natural.height))
            shortestSide = min(shortestSide, frame.width, frame.height)
        }
        var scale = min(1, 1 / leastEnlargement)
        if scale * shortestSide < minimumSide { scale = min(1, minimumSide / shortestSide) }
        guard scale < 1 else { return full }

        let fullWidth = full.map(\.maxX).max() ?? 0
        var albumWidth = fullWidth * scale
        var fitted = frames(aspectRatios: aspectRatios, width: albumWidth, maximumHeight: maximumHeight)
        for _ in 0 ..< 3 {
            let shortest = fitted.map { min($0.width, $0.height) }.min() ?? 0
            guard shortest > 0, shortest < minimumSide - 0.001, albumWidth < fullWidth else { break }
            albumWidth = min(fullWidth, albumWidth * minimumSide / shortest)
            fitted = frames(aspectRatios: aspectRatios, width: albumWidth, maximumHeight: maximumHeight)
        }
        return fitted
    }

    static func frames(aspectRatios: [CGFloat], width: CGFloat, maximumHeight: CGFloat = .greatestFiniteMagnitude) -> [CGRect] {
        guard maximumHeight > 0 else { return [] }
        let frames = naturalFrames(aspectRatios: aspectRatios, width: width)
        let height = frames.map(\.maxY).max() ?? 0
        guard height > maximumHeight else { return frames }
        let scale = maximumHeight / height
        return frames.map { $0.applying(CGAffineTransform(scaleX: scale, y: scale)) }
    }

    private static func naturalFrames(aspectRatios: [CGFloat], width: CGFloat) -> [CGRect] {
        guard !aspectRatios.isEmpty, width.isFinite, width > 0 else { return [] }
        let spacing = min(Self.spacing, width / CGFloat(aspectRatios.count + 1))
        let ratios = aspectRatios.map { $0.isFinite && $0 > 0 ? min(100, max(0.01, $0)) : 1 }
        if ratios.count == 1 {
            let height = min(width / ratios[0], 540)
            return [CGRect(x: 0, y: 0, width: min(width, height * ratios[0]), height: height)]
        }
        if ratios.count == 3, ratios[0] < 0.8 {
            let height = min(width * 1.1, 540)
            let left = (width - spacing) * 0.56
            let right = width - left - spacing
            let top = (height - spacing) * ratios[2] / (ratios[1] + ratios[2])
            return [
                CGRect(x: 0, y: 0, width: left, height: height),
                CGRect(x: left + spacing, y: 0, width: right, height: top),
                CGRect(x: left + spacing, y: top + spacing, width: right, height: height - top - spacing),
            ]
        }
        let cropped = ratios.map { min(2, max(0.5, $0)) }
        let rows: [Int]
        if ratios.count == 2, ratios.allSatisfy({ $0 > 1.4 }) {
            rows = [1, 1]
        } else if (3 ... 4).contains(ratios.count), ratios[0] > 1.2 {
            rows = [1, ratios.count - 1]
        } else {
            var costs = Array(repeating: CGFloat.infinity, count: cropped.count + 1)
            var counts = Array(repeating: 0, count: cropped.count)
            costs[cropped.count] = 0
            for start in cropped.indices.reversed() {
                for count in 1 ... min(3, cropped.count - start) {
                    let sum = cropped[start ..< (start + count)].reduce(0, +)
                    let deviation = (width - spacing * CGFloat(count - 1)) / sum / width - 0.5
                    let cost = deviation * deviation + (count == 1 ? 0.8 : 0) + costs[start + count]
                    if cost < costs[start] {
                        costs[start] = cost
                        counts[start] = count
                    }
                }
            }
            var result: [Int] = []
            var start = 0
            while start < cropped.count {
                result.append(counts[start])
                start += counts[start]
            }
            rows = result
        }
        var frames: [CGRect] = []
        var index = 0
        var y: CGFloat = 0
        for count in rows {
            let sum = cropped[index ..< (index + count)].reduce(0, +)
            let height = (width - spacing * CGFloat(count - 1)) / sum
            var x: CGFloat = 0
            for column in 0 ..< count {
                let tileWidth = column == count - 1 ? width - x : cropped[index] * height
                frames.append(CGRect(x: x, y: y, width: tileWidth, height: height))
                x += tileWidth + spacing
                index += 1
            }
            y += height + spacing
        }
        return frames
    }
}
