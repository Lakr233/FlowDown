import Combine
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

private let fdTemplateUTType = UTType(filenameExtension: "fdtemplate") ?? .data
private let fdTemplateTypeIdentifier = fdTemplateUTType.identifier

class ChatTemplateListController: UIViewController {
    enum Section { case main }

    private var cancellables = Set<AnyCancellable>()
    private var pendingReload: (items: [ChatTemplate.ID], animated: Bool)?
    let tableView = UITableView(frame: .zero, style: .plain)
    lazy var menuHost = MenuHost.makeChatTemplateHost(viewController: self, screen: .chatTemplateListRow)

    init() { super.init(nibName: nil, bundle: nil) }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    lazy var dataSource = UITableViewDiffableDataSource<Section, ChatTemplate.ID>(tableView: tableView) { [weak self] tableView, _, itemID in
        let cell = tableView.dequeueReusableCell(withIdentifier: "Cell") as! Cell
        cell.load(itemID)
        if let self, let subject = ChatTemplateMenuExecutor.subject(for: itemID) {
            cell.accessibilityCustomActions = self.menuHost.accessibilityCustomActions(
                for: subject,
                facts: MenuFacts(),
                excludingPrimary: .editChatTemplate,
            )
        } else {
            cell.accessibilityCustomActions = nil
        }
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(tableView)
        tableView.with {
            $0.delegate = self
            $0.dataSource = dataSource
            $0.dragDelegate = self
            $0.dropDelegate = self
            $0.dragInteractionEnabled = true
            $0.separatorStyle = .singleLine
            $0.separatorInset = .zero
            $0.backgroundColor = .clear
            $0.allowsMultipleSelection = false
            $0.register(Cell.self, forCellReuseIdentifier: "Cell")
        }
        dataSource.defaultRowAnimation = .fade
        menuHost.rowTable = tableView
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }

        navigationItem.rightBarButtonItem = MenuHost.barButtonItem(
            title: String(localized: "Add"),
            symbol: "plus",
            priority: .standard,
        ) { [weak self] in
            self?.createAddTemplateMenuItems() ?? []
        }

        ChatTemplateManager.shared.$templates.dropFirst().ensureMainThread()
            .sink { [weak self] templates in self?.reload(items: Array(templates.keys), animated: true) }
            .store(in: &cancellables)
        reload(items: Array(ChatTemplateManager.shared.templates.keys), animated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // What was just added has to be in the list on the way back.
        menuHost.closeSwipe()
    }

    func reload(items: [ChatTemplate.ID], animated: Bool) {
        if menuHost.isHoldingRow {
            let validIDs = Set(items.map(\.uuidString))
            menuHost.dismissContextMenu(in: tableView) { itemID in
                validIDs.contains(itemID.payload)
            }
            let shouldSchedule = pendingReload == nil
            pendingReload = (items, animated)
            if shouldSchedule {
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self, let pending = pendingReload else { return }
                    pendingReload = nil
                    reload(items: pending.items, animated: pending.animated)
                }
            }
            return
        }
        // This list is newer than the one that still waits.
        pendingReload = nil

        var snapshot = NSDiffableDataSourceSnapshot<Section, ChatTemplate.ID>()
        snapshot.appendSections([.main])
        snapshot.appendItems(items)
        dataSource.apply(snapshot, animatingDifferences: animated)
        Task { @MainActor [weak self] in
            guard let self, !menuHost.isHoldingRow else { return }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(tableView.indexPathsForVisibleRows?.compactMap { self.dataSource.itemIdentifier(for: $0) } ?? [])
            dataSource.apply(snapshot, animatingDifferences: animated)
        }
    }

    func createAddTemplateMenuItems() -> [UIMenuElement] {
        [
            inlineMenu("Chat Template", [
                menuAction("Create Template", icon: "plus") { [weak self] in
                    var template = ChatTemplate()
                    template.name = String(localized: "Template \(ChatTemplateManager.shared.templates.count + 1)")
                    ChatTemplateManager.shared.addTemplate(template)
                    Task { @MainActor [weak self] in
                        self?.navigationController?.pushViewController(ChatTemplateEditorController(templateIdentifier: template.id), animated: true)
                    }
                },
            ]),
            inlineMenu("Import", [
                menuAction("Import from File", icon: "doc") { [weak self] in self?.presentDocumentPicker() },
            ]),
        ]
    }

    func presentDocumentPicker() { presentFilePicker(types: [fdTemplateUTType], delegate: self) }

    fileprivate func indexPath(for itemID: MenuItemID) -> IndexPath? {
        guard let uuid = UUID(uuidString: itemID.payload) else { return nil }
        return dataSource.indexPath(for: uuid)
    }

    class Cell: UITableViewCell {
        var identifier: ChatTemplate.ID?
        lazy var view = ConfigurablePageView { [weak self] in self?.identifier.map(ChatTemplateEditorController.init(templateIdentifier:)) }

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            commonInit()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            commonInit()
        }

        func commonInit() {
            selectionStyle = .none
            contentView.addSubview(view)
            view.snp.makeConstraints { $0.edges.equalToSuperview().inset(20) }
            view.descriptionLabel.numberOfLines = 1
            view.descriptionLabel.lineBreakMode = .byTruncatingTail
            view.isUserInteractionEnabled = false
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            identifier = nil
            accessibilityCustomActions = nil
        }

        func load(_ itemID: ChatTemplate.ID) {
            identifier = itemID
            guard let template = ChatTemplateManager.shared.template(for: itemID) else {
                prepareForReuse()
                return
            }
            view.configure(icon: UIImage(data: template.avatar) ?? UIImage(systemName: "person.crop.circle.fill"))
            view.configure(title: "\(template.name)")
            view.configure(description: "\(template.prompt)")
        }
    }
}

extension ChatTemplateListController: UITableViewDelegate, UIDocumentPickerDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
              ChatTemplateManager.shared.template(for: itemID) != nil
        else { return }
        navigationController?.pushViewController(ChatTemplateEditorController(templateIdentifier: itemID), animated: true)
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt _: IndexPath) -> UISwipeActionsConfiguration? {
        nil
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let itemID = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return menuHost.trailingSwipeActions { ChatTemplateMenuExecutor.subject(for: itemID).map { ($0, MenuFacts()) } }
    }

    func tableView(_: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        menuHost.swipeWillOpen(identifier: dataSource.itemIdentifier(for: indexPath).map(MenuItemID.chatTemplate))
    }

    func tableView(_: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        menuHost.rowWasLetGo(identifier: indexPath.flatMap { dataSource.itemIdentifier(for: $0) }.map(MenuItemID.chatTemplate))
    }

    func tableView(_: UITableView, dragSessionDidEnd _: UIDragSession) {
        menuHost.rowWasLetGo()
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
              let subject = ChatTemplateMenuExecutor.subject(for: itemID)
        else { return nil }
        return menuHost.contextMenuConfiguration(
            for: subject,
            id: .chatTemplate(itemID),
            facts: { MenuFacts() },
        )
    }

    func tableView(_ tableView: UITableView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_ tableView: UITableView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_: UITableView, willDisplayContextMenu configuration: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        menuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    func tableView(_: UITableView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        menuHost.contextMenuWillEnd()
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        presentBatchImport(
            urls: urls, progressTitle: "Importing Templates",
            partialFailureMessage: { "\($0) templates imported successfully, \($1) failed." },
            successTitle: { "Imported \($0) templates." },
        ) { data in _ = try await MainActor.run { try ChatTemplateManager.shared.importTemplate(from: data) } }
    }

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
              let template = ChatTemplateManager.shared.template(for: itemID)
        else { return [] }
        let dragItem = MenuHost.fileDragItem(
            typeIdentifier: fdTemplateTypeIdentifier,
            suggestedName: "\(template.name).fdtemplate",
            localObject: itemID,
            encode: { try ChatTemplateManager.shared.exportTemplateData(template) },
        )
        return dragItem.map { [$0] } ?? []
    }

    func tableView(_: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard sourceIndexPath != destinationIndexPath,
              let source = dataSource.itemIdentifier(for: sourceIndexPath),
              let destination = dataSource.itemIdentifier(for: destinationIndexPath),
              source != destination else { return }
        var snapshot = dataSource.snapshot()
        if sourceIndexPath.row < destinationIndexPath.row { snapshot.moveItem(source, afterItem: destination) }
        else { snapshot.moveItem(source, beforeItem: destination) }
        dataSource.apply(snapshot, animatingDifferences: false)
        ChatTemplateManager.shared.reorderTemplates(dataSource.snapshot().itemIdentifiers(inSection: .main))
    }

    func tableView(_: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath _: IndexPath?) -> UITableViewDropProposal {
        let isLocal = session.localDragSession != nil
        let payload: MenuDragPayload = if isLocal, let templateID = session.localDragSession?.items.first?.localObject as? ChatTemplate.ID {
            .templateReorder(templateID)
        } else if !isLocal, session.hasItemsConforming(toTypeIdentifiers: [fdTemplateTypeIdentifier]) {
            .templateFile
        } else {
            .unsupported
        }
        let proposal = MenuDragDrop.propose(payload: payload, destination: .chatTemplateList(isLocalReorder: isLocal))
        switch proposal.operation {
        case .move:
            return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
        case .copy:
            return UITableViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath)
        default:
            return MenuHost.tableDropProposal(from: proposal)
        }
    }

    func tableView(_ tableView: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard let destination = coordinator.destinationIndexPath else { return }
        var externalProviders: [NSItemProvider] = []
        for item in coordinator.items {
            if let source = item.sourceIndexPath {
                tableView.performBatchUpdates { self.tableView(tableView, moveRowAt: source, to: destination) }
                coordinator.drop(item.dragItem, toRowAt: destination)
            } else if item.dragItem.itemProvider.hasItemConformingToTypeIdentifier(fdTemplateTypeIdentifier) {
                externalProviders.append(item.dragItem.itemProvider)
                coordinator.drop(item.dragItem, toRowAt: destination)
            }
        }
        MenuHost.enqueueDroppedData(
            providers: externalProviders,
            typeIdentifiers: [fdTemplateTypeIdentifier, UTType.fileURL.identifier],
            label: "template",
            onData: { _ = try ChatTemplateManager.shared.importTemplate(from: $0) },
        )
    }
}
