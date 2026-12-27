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
    /// Photos that are still loading, shown after the attachments.
    private(set) var loadingIDs: [ItemIdentifier] = []
    var isDeletable = true { didSet { collectionView.reloadData() } }
    var contextMenuConfigurationProvider: ((Item, IndexPath) -> UIContextMenuConfiguration?)?
    var accessibilityCustomActionsProvider: ((Item) -> [UIAccessibilityCustomAction])? {
        didSet { refreshVisibleAccessibilityActions() }
    }
    var previewForContextMenuProvider: ((UICollectionView, UIContextMenuConfiguration) -> UITargetedPreview?)?
    /// Opens an item tapped; without it the bar shows the item itself.
    var onOpen: ((Item) -> Void)?
    private var previewItemDataSource: Any?

    private lazy var dataSource = DataSource(collectionView: collectionView) { [weak self] cv, indexPath, id in
        guard let self else { return UICollectionViewCell() }
        let cell = cv.dequeueReusableCell(withReuseIdentifier: Self.cellID, for: indexPath) as! AttachmentCell
        cell.isDeletable = isDeletable
        guard let item = attachments[id] else {
            cell.configure(loading: id)
            return cell
        }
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
        let itemWidth = attachments.values.reduce(CGFloat(0)) { $0 + itemSize(for: $1.type).width } + CGFloat(loadingIDs.count) * itemSize.width
        return CGSize(width: itemWidth + CGFloat(attachments.count + loadingIDs.count) * itemSpacing + inset.left + inset.right, height: itemSize.height + inset.top + inset.bottom)
    }

    private func updateDataSource() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, ItemIdentifier>()
        snapshot.appendSections([.main])
        snapshot.appendItems(Array(attachments.keys) + loadingIDs)
        dataSource.apply(snapshot)
        if let editor = ancestor(of: RichEditorView.self) {
            editor.updateVisualInputHint()
            editor.publishNewEditorStatus()
        }
        doWithAnimation { self.heightPublisher.send(self.attachments.isEmpty && self.loadingIDs.isEmpty ? 0 : self.itemSize.height + self.inset.top + self.inset.bottom) }
    }

    /// The person's tap on the X of a cell.
    func delete(itemIdentifier: Item.ID?) {
        guard let itemIdentifier else { return }
        let editor = ancestor(of: RichEditorView.self)
        if let editor { ShortcutPendingSendCoordinator.shared.consumePendingSend(for: editor.storage.id) }
        if loadingIDs.contains(itemIdentifier) {
            editor?.cancelLoadingPhoto(itemIdentifier)
            return
        }
        let removed = attachments.removeValue(forKey: itemIdentifier)
        if let removed {
            LargeTextAttachmentStaging.removeIfUnreferenced(removed.stagedFileName)
        }
        if let editor, !attachments.values.contains(where: \.hasReadableFullTextOriginal) {
            editor.lastAlertedLargeTextToolState = nil
        }
    }

    func show(loading ids: [ItemIdentifier]) {
        guard loadingIDs != ids else { return }
        loadingIDs = ids
        updateDataSource()
    }

    /// `loadingID` is the cell that stood for the item; both change in one step, so the bar does not close in between.
    func insert(item: Item, replacingLoading loadingID: ItemIdentifier?) {
        loadingIDs.removeAll { $0 == loadingID }
        insert(item: item)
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

    enum TextAttachmentPreviewTarget: Equatable {
        case quickLook(URL)
        case readOnlyExcerpt(text: String, title: String?)
        case editableText(text: String)
        case htmlPage(text: String)
    }

    static func resolvePreviewTarget(
        for item: Item,
        isComposer: Bool,
        fullFileURL: URL?,
        runsPage: Bool = false,
    ) -> TextAttachmentPreviewTarget {
        if item.isTruncated {
            if let fullFileURL, FileManager.default.fileExists(atPath: fullFileURL.path) {
                return .quickLook(fullFileURL)
            }
            return .readOnlyExcerpt(text: item.textRepresentation, title: item.name.nilIfEmpty)
        }
        if isComposer {
            return .editableText(text: item.textRepresentation)
        }
        if runsPage, ["html", "htm"].contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
            return .htmlPage(text: item.textRepresentation)
        }
        return .readOnlyExcerpt(text: item.textRepresentation, title: item.name.nilIfEmpty)
    }

    /// Deduplicates rapid double-taps on message attachment preview while async `files/` resolution is in flight.
    @MainActor private static var inFlightMessagePreviewViews: Set<ObjectIdentifier> = []

    func presentPreview(for item: Item) {
        assert(Thread.isMainThread)
        if let storage, item.type == .text {
            if item.isTruncated {
                let stagedURL = LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName)
                if let ds = Self.presentTruncatedTextPreview(for: item, fullFileURL: stagedURL, from: self) {
                    previewItemDataSource = ds
                }
                return
            }
            let controller = TextEditorController(text: item.textRepresentation) { [weak self] output in
                guard let self else { return }
                let editor = ancestor(of: RichEditorView.self)
                do {
                    let prepared = try LargeTextAttachmentProcessor.prepare(
                        text: output,
                        preferredName: item.name,
                        stageOriginal: true,
                    )
                    guard (try? prepared.textRepresentation.write(to: storage.absoluteURL(item.storageSuffix), atomically: true, encoding: .utf8)) != nil else {
                        LargeTextAttachmentStaging.remove(fileName: prepared.stagedFileName)
                        return
                    }
                    var attachment = item
                    attachment.textRepresentation = prepared.textRepresentation
                    attachment.isTruncated = prepared.isTruncated
                    attachment.totalLines = prepared.isTruncated ? prepared.totalLines : nil
                    attachment.totalCharacters = prepared.isTruncated ? prepared.totalCharacters : nil
                    attachment.originalByteCount = prepared.isTruncated ? prepared.originalByteCount : nil
                    attachment.stagedFileName = prepared.stagedFileName
                    attachment.conversationFile = nil
                    insert(item: attachment)
                    if attachment.hasReadableFullTextOriginal {
                        editor?.scheduleLargeTextToolAlertIfNeeded(for: storage)
                    }
                } catch LargeTextAttachmentProcessor.Error.textTooLong {
                    editor?.delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
                } catch {
                    editor?.delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
                }
            }
            parentViewController?.present(controller, animated: true)
            return
        }
        if let onOpen { return onOpen(item) }
        if let ds = Self.presentReadOnlyPreview(for: item, storage: storage, from: self) {
            previewItemDataSource = ds
        }
    }

    @MainActor
    static func presentMessageAttachmentPreview(
        for item: Item,
        context: MessageAttachmentMenuContext?,
        from view: UIView,
        runsPage: Bool = false,
        retain: @escaping @MainActor (Any?) -> Void,
    ) {
        if item.type == .text, item.isTruncated {
            if let resolveConversationFile = context?.resolveConversationFile {
                let viewKey = ObjectIdentifier(view)
                guard inFlightMessagePreviewViews.insert(viewKey).inserted else { return }
                Task { @MainActor [weak view] in
                    defer { inFlightMessagePreviewViews.remove(viewKey) }
                    guard let view else { return }
                    switch await resolveConversationFile(item) {
                    case let .available(url):
                        if let ds = Self.presentTruncatedTextPreview(for: item, fullFileURL: url, from: view) {
                            retain(ds)
                        }
                    case .notDownloaded:
                        (context?.viewControllerProvider() ?? view.parentViewController)?.presentSimpleAlert(
                            title: "Downloading Conversation",
                            message: "This conversation is downloading from iCloud. Please try again shortly.",
                        )
                    case .missing:
                        let fallbackURL = LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName)
                        if let ds = Self.presentTruncatedTextPreview(for: item, fullFileURL: fallbackURL, from: view) {
                            retain(ds)
                        }
                    }
                }
            } else {
                let fallbackURL = LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName)
                if let ds = Self.presentTruncatedTextPreview(for: item, fullFileURL: fallbackURL, from: view) {
                    retain(ds)
                }
            }
            return
        }
        if let ds = Self.presentReadOnlyPreview(for: item, from: view, runsPage: runsPage) {
            retain(ds)
        }
    }

    @discardableResult
    static func presentTruncatedTextPreview(for item: Item, fullFileURL: URL?, from view: UIView) -> Any? {
        assert(Thread.isMainThread)
        guard let presenter = view.parentViewController else { return nil }
        if let fullFileURL, let previewDataSource = makeQuickLookDataSource(forFileAt: fullFileURL, displayName: item.name) {
            let controller = QLPreviewController()
            controller.dataSource = previewDataSource
            controller.delegate = previewDataSource
            if presenter.presentOnTop(controller, animated: true) {
                return previewDataSource
            }
            return nil
        }
        let fallback = TextEditorController(text: item.textRepresentation, readOnly: true, title: item.name.nilIfEmpty)
        presenter.presentOnTop(fallback, animated: true)
        return nil
    }

    /// - Parameter runsPage: whether a web page opens as the page (`textPreview`).
    @discardableResult
    static func presentReadOnlyPreview(
        for item: Item,
        storage: TemporaryStorage? = nil,
        fullFileURL: URL? = nil,
        from view: UIView,
        runsPage: Bool = false,
    ) -> Any? {
        assert(Thread.isMainThread)
        let presenter = view.parentViewController
        if item.type == .text {
            if item.isTruncated {
                let resolved = fullFileURL ?? LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName)
                return presentTruncatedTextPreview(for: item, fullFileURL: resolved, from: view)
            }
            presenter?.present(textPreview(for: item, runsPage: runsPage), animated: true)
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

    /// Creates a disposable temp copy of `sourceURL` with a clean display filename so `QLPreviewController`
    /// renders the full file and cleans up ONLY the disposable copy on dismiss/deinit, never touching `sourceURL`.
    static func makeQuickLookDataSource(forFileAt sourceURL: URL, displayName: String) -> SingleItemDataSource? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        let stagingDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        let previewName = LargeTextAttachmentProcessor.previewFileName(for: displayName, fallback: sourceURL.lastPathComponent)
        let dest = stagingDir.appendingPathComponent(previewName, isDirectory: false)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            return nil
        }
        return SingleItemDataSource(url: dest) {
            try? FileManager.default.removeItem(at: stagingDir)
        }
    }

    /// With `runsPage` (a page the model wrote for the user) a web page opens as the page, its scripts running, with a
    /// button to share the file; Quick Look may leave them out, and a page can be nothing without them. Any other text, a
    /// page from elsewhere too, opens as text under the file's name.
    static func textPreview(for item: Item, runsPage: Bool = false) -> UIViewController {
        if runsPage, ["html", "htm"].contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
            let page = HTMLPreviewController(content: item.textRepresentation, file: MessageMenuExecutor.exportFile(for: item))
            return MessageListView.modalHolder(for: page, fixedSize: true)
        }
        return TextEditorController(text: item.textRepresentation, readOnly: true, title: item.name.nilIfEmpty)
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
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return .zero }
        return attachments[id].map { itemSize(for: $0.type) } ?? itemSize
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
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private var itemID: AttachmentsBar.ItemIdentifier?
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
            self?.ancestor(of: AttachmentsBar.self)?.delete(itemIdentifier: self?.itemID)
        }, for: .touchUpInside)
        deleteButton.accessibilityLabel = String(localized: "Delete")
        [imageView, nameLabel, textLabel, loadingIndicator, deleteButton].forEach(contentShaper.addSubview)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        itemID = nil
        accessibilityCustomActions = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let iconSize: CGFloat = 20
        let inset: CGFloat = 4
        contentShaper.frame = contentView.bounds
        imageView.frame = contentView.bounds
        loadingIndicator.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        deleteButton.isHidden = !isDeletable
        deleteButton.frame = CGRect(x: bounds.width - inset - iconSize, y: inset, width: iconSize, height: iconSize)
        deleteButton.layer.cornerRadius = iconSize / 2
        nameLabel.frame = CGRect(x: inset, y: inset, width: bounds.width - inset * 3 - (isDeletable ? iconSize : 0), height: iconSize)
        textLabel.frame = CGRect(x: inset, y: nameLabel.frame.maxY + inset, width: bounds.width - inset * 2, height: bounds.height - nameLabel.frame.maxY - inset * 2)
    }

    func configure(loading id: AttachmentsBar.ItemIdentifier) {
        itemID = id
        [imageView, nameLabel, textLabel].forEach { $0.isHidden = true }
        loadingIndicator.startAnimating()
    }

    func configure(item: AttachmentsBar.Item) {
        itemID = item.id
        loadingIndicator.stopAnimating()
        let isImage = item.type == .image
        imageView.isHidden = !isImage
        nameLabel.isHidden = isImage
        textLabel.isHidden = isImage
        if isImage {
            imageView.image = UIImage(data: item.previewImage)
        } else {
            nameLabel.text = item.name
            textLabel.text = item.type == .text
                // Cut first: the file can be a million characters long, and this runs for every card that comes into view.
                ? String(item.textRepresentation.prefix(500)).replacingOccurrences(of: "\n", with: " ")
                : item.textRepresentation
        }
    }
}

final class SingleItemDataSource: NSObject, QLPreviewControllerDelegate, QLPreviewControllerDataSource {
    private let url: NSURL
    private var cleanup: (() -> Void)?

    var previewURL: URL { url as URL }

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
