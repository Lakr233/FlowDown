import AlignedCollectionViewFlowLayout
import OrderedCollections
import QuickLook
import UIKit

class AttachmentsBar: EditorSectionView {
    enum Section { case main }
    typealias Item = RichEditorView.Object.Attachment
    typealias ItemIdentifier = Item.ID
    typealias DataSource = UICollectionViewDiffableDataSource<Section, ItemIdentifier>

    static let itemHeight: CGFloat = 80
    static let itemCornerRadius: CGFloat = 10
    private static let cellID = "AttachmentCell"

    let collectionView: UICollectionView
    let collectionViewLayout = AlignedCollectionViewFlowLayout(horizontalAlignment: .justified, verticalAlignment: .center)
    var inset = UIEdgeInsets(top: 10, left: 10, bottom: 0, right: 10)
    let itemSpacing: CGFloat = 10
    let itemSize = CGSize(width: 80, height: AttachmentsBar.itemHeight)

    var attachments: OrderedDictionary<ItemIdentifier, Item> = [:] { didSet { updateDataSource() } }
    var isDeletable = true { didSet { collectionView.reloadData() } }
    var contextMenuConfigurationProvider: ((Item, IndexPath) -> UIContextMenuConfiguration?)?
    var accessibilityCustomActionsProvider: ((Item) -> [UIAccessibilityCustomAction])? {
        didSet { refreshVisibleAccessibilityActions() }
    }
    var previewForContextMenuProvider: ((UICollectionView, UIContextMenuConfiguration) -> UITargetedPreview?)?
    private var previewItemDataSource: Any?

    private lazy var dataSource = DataSource(collectionView: collectionView) { [weak self] cv, indexPath, id in
        guard let self, let item = attachments[id] else { return UICollectionViewCell() }
        let cell = cv.dequeueReusableCell(withReuseIdentifier: Self.cellID, for: indexPath) as! AttachmentCell
        cell.isDeletable = isDeletable
        cell.configure(item: item)
        cell.accessibilityCustomActions = isDeletable ? nil : accessibilityCustomActionsProvider?(item)
        return cell
    }

    required init() {
        collectionViewLayout.scrollDirection = .horizontal
        collectionViewLayout.minimumInteritemSpacing = itemSpacing
        collectionViewLayout.minimumLineSpacing = itemSpacing
        collectionViewLayout.sectionInset = UIEdgeInsets(top: 0, left: inset.left, bottom: 0, right: inset.right)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: collectionViewLayout)
        collectionView.backgroundColor = .clear
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.register(AttachmentCell.self, forCellWithReuseIdentifier: Self.cellID)
        super.init()
        collectionView.delegate = self
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        addSubview(collectionView)
        updateDataSource()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        collectionView.frame = CGRect(x: 0, y: inset.top, width: bounds.width, height: itemSize.height)
    }

    func idealSize() -> CGSize {
        let itemWidth = attachments.values.reduce(CGFloat(0)) { $0 + itemSize(for: $1.type).width }
        return CGSize(width: itemWidth + CGFloat(attachments.count) * itemSpacing + inset.left + inset.right, height: itemSize.height + inset.top + inset.bottom)
    }

    private func updateDataSource() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, ItemIdentifier>()
        snapshot.appendSections([.main])
        snapshot.appendItems(Array(attachments.keys))
        dataSource.apply(snapshot)
        if let editor = ancestor(of: RichEditorView.self) {
            editor.updateVisualInputHint()
            editor.publishNewEditorStatus()
        }
        doWithAnimation { self.heightPublisher.send(self.attachments.isEmpty ? 0 : self.itemSize.height + self.inset.top + self.inset.bottom) }
    }

    func delete(itemIdentifier: Item.ID?) {
        guard let itemIdentifier else { return }
        attachments.removeValue(forKey: itemIdentifier)
    }

    func insert(item: Item) {
        attachments.updateValue(item, forKey: item.id)
        var snapshot = dataSource.snapshot()
        snapshot.reloadItems([item.id])
        dataSource.apply(snapshot)
    }

    func deleteAllItems() { attachments.removeAll() }

    func indexPath(for itemID: ItemIdentifier) -> IndexPath? {
        dataSource.indexPath(for: itemID)
    }

    private func refreshVisibleAccessibilityActions() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) else { continue }
            guard !isDeletable,
                  let id = dataSource.itemIdentifier(for: indexPath),
                  let item = attachments[id]
            else {
                cell.accessibilityCustomActions = nil
                continue
            }
            cell.accessibilityCustomActions = accessibilityCustomActionsProvider?(item)
        }
    }
}

extension AttachmentsBar: UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    private var storage: TemporaryStorage? { ancestor(of: RichEditorView.self)?.storage }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        collectionView.cellForItem(at: indexPath)?.puddingAnimate()
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = attachments[id] else { return }
        presentPreview(for: item)
    }

    func collectionView(
        _: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard !isDeletable,
              let id = dataSource.itemIdentifier(for: indexPath),
              let item = attachments[id]
        else { return nil }
        return contextMenuConfigurationProvider?(item, indexPath)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        guard !isDeletable else { return nil }
        return previewForContextMenuProvider?(collectionView, configuration)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        guard !isDeletable else { return nil }
        return previewForContextMenuProvider?(collectionView, configuration)
    }

    func presentPreview(for item: Item) {
        assert(Thread.isMainThread)
        if let storage, item.type == .text {
            let controller = TextEditorController(text: item.textRepresentation) { [weak self] output in
                guard let self, (try? output.write(to: storage.absoluteURL(item.storageSuffix), atomically: true, encoding: .utf8)) != nil else { return }
                var attachment = item
                attachment.textRepresentation = output
                insert(item: attachment)
            }
            parentViewController?.present(controller, animated: true)
            return
        }
        previewItemDataSource = Self.presentReadOnlyPreview(for: item, storage: storage, from: self)
    }

    @discardableResult
    static func presentReadOnlyPreview(for item: Item, storage: TemporaryStorage? = nil, from view: UIView) -> Any? {
        assert(Thread.isMainThread)
        let presenter = view.parentViewController
        if item.type == .text {
            presenter?.present(TextEditorController(text: item.textRepresentation, readOnly: true), animated: true)
            return nil
        }
        if let previewDataSource = makeQuickLookDataSource(for: item, storage: storage) {
            let controller = QLPreviewController()
            controller.dataSource = previewDataSource
            controller.delegate = previewDataSource
            presenter?.present(controller, animated: true)
            return previewDataSource
        }
        if !item.textRepresentation.isEmpty {
            presenter?.present(TextEditorController(text: item.textRepresentation, readOnly: true), animated: true)
        }
        return nil
    }

    private static func makeQuickLookDataSource(for item: Item, storage: TemporaryStorage?) -> SingleItemDataSource? {
        guard item.type != .text, (try? FileManager.default.createDirectory(at: disposableResourcesDir, withIntermediateDirectories: true)) != nil else { return nil }
        let suffixExt = URL(fileURLWithPath: item.storageSuffix).pathExtension
        let ext = suffixExt.isEmpty ? (item.type == .audio ? "m4a" : "png") : suffixExt

        func stage(ext: String, write: (URL) throws -> Void) -> SingleItemDataSource? {
            let dest = disposableResourcesDir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            guard (try? write(dest)) != nil else { return nil }
            return SingleItemDataSource(url: dest) { try? FileManager.default.removeItem(at: dest) }
        }

        if let storage {
            let source = storage.absoluteURL(item.storageSuffix)
            if FileManager.default.fileExists(atPath: source.path),
               let ds = stage(ext: ext, write: { try FileManager.default.copyItem(at: source, to: $0) })
            {
                return ds
            }
        }
        if !item.imageRepresentation.isEmpty { return stage(ext: ext) { try item.imageRepresentation.write(to: $0, options: .atomic) } }
        if item.type == .image, let data = UIImage(data: item.previewImage)?.pngData() { return stage(ext: "png") { try data.write(to: $0, options: .atomic) } }
        return nil
    }

    func collectionView(_: UICollectionView, layout _: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = attachments[id] else { return .zero }
        return itemSize(for: item.type)
    }

    private func itemSize(for type: Item.AttachmentType) -> CGSize {
        type == .image ? itemSize : CGSize(width: itemSize.width * 3, height: itemSize.height)
    }
}

private final class AttachmentCell: UICollectionViewCell {
    private let contentShaper = UIView()
    private let imageView = UIImageView()
    private let nameLabel = UILabel()
    private let textLabel = UILabel()
    private let deleteButton = UIButton(type: .custom)
    private var item: AttachmentsBar.Item?
    var isDeletable = true { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentShaper.clipsToBounds = true
        contentShaper.layer.cornerRadius = AttachmentsBar.itemCornerRadius
        contentShaper.layer.cornerCurve = .continuous
        contentShaper.backgroundColor = .gray.withAlphaComponent(0.1)
        contentView.addSubview(contentShaper)

        imageView.contentMode = .scaleAspectFill
        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        nameLabel.textColor = .label
        textLabel.font = .systemFont(ofSize: 12, weight: .regular)
        textLabel.textColor = .secondaryLabel
        textLabel.numberOfLines = 0

        deleteButton.backgroundColor = .gray.withAlphaComponent(0.75)
        deleteButton.tintColor = UIColor(named: "Background")
        deleteButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .heavy)), for: .normal)
        deleteButton.addAction(UIAction { [weak self] _ in
            self?.deleteButton.puddingAnimate()
            self?.ancestor(of: AttachmentsBar.self)?.delete(itemIdentifier: self?.item?.id)
        }, for: .touchUpInside)
        [imageView, nameLabel, textLabel, deleteButton].forEach(contentShaper.addSubview)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        item = nil
        accessibilityCustomActions = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let iconSize: CGFloat = 20
        let inset: CGFloat = 4
        contentShaper.frame = contentView.bounds
        imageView.frame = contentView.bounds
        deleteButton.isHidden = !isDeletable
        deleteButton.frame = CGRect(x: bounds.width - inset - iconSize, y: inset, width: iconSize, height: iconSize)
        deleteButton.layer.cornerRadius = iconSize / 2
        nameLabel.frame = CGRect(x: inset, y: inset, width: bounds.width - inset * 3 - (isDeletable ? iconSize : 0), height: iconSize)
        textLabel.frame = CGRect(x: inset, y: nameLabel.frame.maxY + inset, width: bounds.width - inset * 2, height: bounds.height - nameLabel.frame.maxY - inset * 2)
    }

    func configure(item: AttachmentsBar.Item) {
        self.item = item
        let isImage = item.type == .image
        imageView.isHidden = !isImage
        nameLabel.isHidden = isImage
        textLabel.isHidden = isImage
        if isImage {
            imageView.image = UIImage(data: item.previewImage)
        } else {
            nameLabel.text = item.name
            textLabel.text = item.type == .text
                ? String(item.textRepresentation.replacingOccurrences(of: "\n", with: " ").prefix(500))
                : item.textRepresentation
        }
    }
}

private final class SingleItemDataSource: NSObject, QLPreviewControllerDelegate, QLPreviewControllerDataSource {
    private let url: NSURL
    private var cleanup: (() -> Void)?

    init(url: URL, cleanup: (() -> Void)? = nil) {
        self.url = url as NSURL
        self.cleanup = cleanup
    }

    func numberOfPreviewItems(in _: QLPreviewController) -> Int { 1 }
    func previewController(_: QLPreviewController, previewItemAt _: Int) -> any QLPreviewItem { url }

    func previewControllerDidDismiss(_: QLPreviewController) {
        cleanup?()
        cleanup = nil
    }

    deinit { cleanup?() }
}
