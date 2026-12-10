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
    let tableView = UITableView(frame: .zero, style: .plain)

    init() { super.init(nibName: nil, bundle: nil) }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    lazy var dataSource = UITableViewDiffableDataSource<Section, ChatTemplate.ID>(tableView: tableView) { tableView, _, itemID in
        let cell = tableView.dequeueReusableCell(withIdentifier: "Cell") as! Cell
        cell.load(itemID)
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
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Add"), image: UIImage(systemName: "plus"),
            menu: UIMenu(children: createAddTemplateMenuItems()),
        )

        ChatTemplateManager.shared.$templates.dropFirst().ensureMainThread()
            .sink { [weak self] templates in self?.reload(items: Array(templates.keys), animated: true) }
            .store(in: &cancellables)
        reload(items: Array(ChatTemplateManager.shared.templates.keys), animated: false)
    }

    func reload(items: [ChatTemplate.ID], animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, ChatTemplate.ID>()
        snapshot.appendSections([.main])
        snapshot.appendItems(items)
        dataSource.apply(snapshot, animatingDifferences: animated)
        Task { @MainActor [self] in
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(tableView.indexPathsForVisibleRows?.compactMap { dataSource.itemIdentifier(for: $0) } ?? [])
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
                inlineMenu("Import", [
                    menuAction("Import from File", icon: "doc") { [weak self] in self?.presentDocumentPicker() },
                ]),
            ]),
        ]
    }

    func presentDocumentPicker() { presentFilePicker(types: [fdTemplateUTType], delegate: self) }

    class Cell: UITableViewCell, UIContextMenuInteractionDelegate {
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
            contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            identifier = nil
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

        func contextMenuInteraction(_: UIContextMenuInteraction, configurationForMenuAtLocation _: CGPoint) -> UIContextMenuConfiguration? {
            guard let identifier else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                inlineMenu([menuAction("Delete", icon: "trash", attributes: .destructive) { ChatTemplateManager.shared.remove(for: identifier) }])
            }
        }
    }
}

extension ChatTemplateListController: UITableViewDelegate, UIDocumentPickerDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let itemID = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { _, _, completion in
            guard let template = ChatTemplateManager.shared.template(for: itemID) else {
                assertionFailure()
                completion(false)
                return
            }
            assert(template.id == itemID)
            ChatTemplateManager.shared.remove(for: template.id)
            completion(true)
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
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
              let template = ChatTemplateManager.shared.template(for: itemID) else { return [] }
        return [makeFileDragItem(typeIdentifier: fdTemplateTypeIdentifier, suggestedName: "\(template.name).fdtemplate", localObject: itemID) {
            try ChatTemplateManager.shared.exportTemplateData(template)
        }]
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
        if session.localDragSession != nil { return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath) }
        if session.hasItemsConforming(toTypeIdentifiers: [fdTemplateTypeIdentifier]) { return UITableViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath) }
        return UITableViewDropProposal(operation: .cancel)
    }

    func tableView(_ tableView: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard let destination = coordinator.destinationIndexPath else { return }
        for item in coordinator.items {
            if let source = item.sourceIndexPath {
                tableView.performBatchUpdates { self.tableView(tableView, moveRowAt: source, to: destination) }
                coordinator.drop(item.dragItem, toRowAt: destination)
            } else if item.dragItem.itemProvider.hasItemConformingToTypeIdentifier(fdTemplateTypeIdentifier) {
                loadDroppedData(from: item.dragItem.itemProvider, typeIdentifier: fdTemplateTypeIdentifier, label: "template") {
                    _ = try ChatTemplateManager.shared.importTemplate(from: $0)
                }
                coordinator.drop(item.dragItem, toRowAt: destination)
            }
        }
    }
}
