import Combine
import ConfigurableKit
import MLX
import Storage
import UIKit
import UniformTypeIdentifiers

extension SettingController.SettingContent {
    class ModelController: UIViewController {
        private static let modelDropTypeIdentifiers: [String] = [
            UTType(filenameExtension: "fdmodel")?.identifier ?? "wiki.qaq.fdmodel",
            LocalModel.packageTypeIdentifier,
            UTType.zip.identifier,
            UTType.propertyList.identifier,
            UTType.fileURL.identifier,
        ]

        enum ModelType: String { case subscription, local, cloud }
        struct ModelViewModel: Hashable {
            let type: ModelType
            let identifier: String
        }

        typealias DataSource = UITableViewDiffableDataSource<ModelType, ModelViewModel>
        typealias Snapshot = NSDiffableDataSourceSnapshot<ModelType, ModelViewModel>

        let tableView = UITableView(frame: .zero, style: .plain)
        let noMatchLabel = UILabel().with {
            $0.text = String(localized: "No Matching Models")
            $0.font = .systemFont(ofSize: 14, weight: .medium)
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.isHidden = true
        }
        lazy var dataSource: DataSource = DataSource(tableView: tableView) { [weak self] tableView, indexPath, item in
            let cell = tableView.dequeueReusableCell(withIdentifier: "ModelCell", for: indexPath) as! ConfigurablePageCell
            if item.type == .local, let model = ModelManager.shared.localModel(identifier: item.identifier) {
                cell.configure(icon: .modelLocal, title: model.modelDisplayName, description: model.tags.joinedWithLocalizedComma())
            } else if item.type == .cloud, let model = ModelManager.shared.cloudModel(identifier: item.identifier) {
                let description: String = if let missing = ModelManager.shared.missingSecretMessage(forCloudModel: model.id) {
                    ([missing] + model.tags).joinedWithLocalizedComma()
                } else {
                    model.tags.joinedWithLocalizedComma()
                }
                cell.configure(icon: .modelCloud, title: model.modelDisplayName, description: description)
            } else if item.type == .subscription, let account = SubscriptionAccountSource.shared.account(item.identifier) {
                cell.configure(icon: account.provider.page.icon, title: account.provider.title, description: account.listDescription)
            }
            if let self, let subject = self.menuSubject(for: item) {
                cell.accessibilityCustomActions = self.menuHost.accessibilityCustomActions(for: subject, facts: MenuFacts())
            } else {
                cell.accessibilityCustomActions = nil
            }
            return cell
        }
        lazy var menuHost = MenuHost.makeModelHost(viewController: self, screen: .modelListRow)
        private var hasPendingDataSourceUpdate = false
        private var hasPendingVisibleItemsUpdate = false
        var cancellable: Set<AnyCancellable> = []

        @TypedStorage(key: "ModelController.showCloudModel", defaultValue: true)
        var showCloudModels { didSet { showOtherModels() } }

        @TypedStorage(key: "ModelController.showLocalModel", defaultValue: true)
        var showLocalModels { didSet { showOtherModels() } }

        lazy var addItem = MenuHost.barButtonItem(
            title: String(localized: "Add Model"),
            symbol: "plus",
            priority: .high,
        ) { [weak self] in
            self?.createAddModelMenuItems() ?? []
        }

        lazy var filterBarItem = MenuHost.barButtonItem(
            title: String(localized: "Filter Options"),
            symbol: "line.3.horizontal.decrease",
            priority: .low,
            menuTitle: String(localized: "Filter Options"),
        ) { [weak self] in
            self?.createFilterMenuItems() ?? []
        }

        var searchKey: String { navigationItem.searchController?.searchBar.text ?? "" }

        init() {
            super.init(nibName: nil, bundle: nil)
            tableView.register(ConfigurablePageCell.self, forCellReuseIdentifier: "ModelCell")
            _ = dataSource
            title = String(localized: "Model Management")
            Publishers.CombineLatest(ModelManager.shared.localModels.removeDuplicates(), ModelManager.shared.cloudModels.removeDuplicates())
                .ensureMainThread().sink { [weak self] _ in self?.updateDataSource() }.store(in: &cancellable)
            SubscriptionAccountSource.shared.accounts.dropFirst()
                .ensureMainThread().sink { [weak self] _ in self?.updateDataSource() }.store(in: &cancellable)
            ModelManager.shared.secretStateChangedPublisher
                .ensureMainThread().sink { [weak self] _ in self?.updateVisibleItems() }.store(in: &cancellable)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .background
            tableView.with {
                $0.separatorStyle = .singleLine
                $0.separatorInset = .zero
                $0.backgroundColor = .clear
                $0.delegate = self
                $0.allowsMultipleSelection = false
                $0.dragDelegate = self
                $0.dropDelegate = self
                $0.dragInteractionEnabled = true
            }
            dataSource.defaultRowAnimation = .fade
            menuHost.rowTable = tableView
            view.addSubview(tableView)
            tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
            view.addSubview(noMatchLabel)
            noMatchLabel.snp.makeConstraints { make in
                make.top.equalTo(view.safeAreaLayoutGuide)
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
                make.horizontalEdges.equalTo(view.safeAreaLayoutGuide).inset(16)
            }
            navigationItem.rightBarButtonItems = [addItem, filterBarItem]
            attachSearchController(placeholder: "Search Model", delegate: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // Only after returning so a cancelled swipe back preserves the editor's model.
            WelcomeExperience.discardBlankPendingCloudModel()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // What was just added has to be in the list on the way back.
            menuHost.closeSwipe()
        }

        func menuSubject(for item: ModelViewModel) -> MenuSubject? {
            switch item.type {
            case .subscription:
                SubscriptionAccountSource.shared.account(item.identifier)?.menuSubject
            case .local:
                ModelMenuExecutor.subject(forLocalModelID: item.identifier)
            case .cloud:
                ModelMenuExecutor.subject(forCloudModelID: item.identifier)
            }
        }

        /// Asked for by the person: a row left open does not keep the list from changing.
        func showOtherModels() {
            menuHost.closeSwipe()
            updateDataSource()
        }

        func updateDataSource() {
            if menuHost.isHoldingRow {
                let localIDs = Set(ModelManager.shared.localModels.value.map(\.id))
                let cloudIDs = Set(ModelManager.shared.cloudModels.value.map(\.id))
                menuHost.dismissContextMenu(in: tableView) { itemID in
                    localIDs.contains(itemID.payload) || cloudIDs.contains(itemID.payload) || SubscriptionAccountSource.shared.account(itemID.payload) != nil
                }
                guard !hasPendingDataSourceUpdate else { return }
                hasPendingDataSourceUpdate = true
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self else { return }
                    hasPendingDataSourceUpdate = false
                    updateDataSource()
                }
                return
            }

            var snapshot = Snapshot()
            let matches: (String) -> Bool = { [searchKey] in searchKey.isEmpty || $0.localizedCaseInsensitiveContains(searchKey) }
            let appendSection: (ModelType, [String], Bool) -> Void = { type, ids, show in
                guard show, !ids.isEmpty else { return }
                snapshot.appendSections([type])
                snapshot.appendItems(ids.map { ModelViewModel(type: type, identifier: $0) }, toSection: type)
            }
            appendSection(.subscription, SubscriptionAccountSource.shared.accounts.value.filter { $0.matches(searchKey) }.map(\.id), showCloudModels)
            appendSection(.local, ModelManager.shared.localModels.value.filter { matches($0.model_identifier) || matches($0.modelDisplayName) }.map(\.id), showLocalModels)
            appendSection(.cloud, ModelManager.shared.cloudModels.value.filter { matches($0.model_identifier) || matches($0.modelDisplayName) }.map(\.id), showCloudModels)
            dataSource.apply(snapshot, animatingDifferences: true)
            noMatchLabel.isHidden = searchKey.isEmpty || snapshot.numberOfItems > 0
            updateVisibleItems()
            updateFilterIcon()
        }

        func updateVisibleItems() {
            if menuHost.isHoldingRow {
                guard !hasPendingVisibleItemsUpdate else { return }
                hasPendingVisibleItemsUpdate = true
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self else { return }
                    hasPendingVisibleItemsUpdate = false
                    updateVisibleItems()
                }
                return
            }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(tableView.indexPathsForVisibleRows?.compactMap { dataSource.itemIdentifier(for: $0) } ?? [])
            dataSource.apply(snapshot, animatingDifferences: true)
        }

        func updateFilterIcon() {
            filterBarItem.image = UIImage(systemName: "line.3.horizontal.decrease")
            filterBarItem.tintColor = (showCloudModels && showLocalModels) ? nil : .accent
        }

        private func openNewCloudModelEditor(profile: CloudModel = CloudModel(deviceId: Storage.deviceId), presentAuth: Bool = false) {
            _ = ModelManager.shared.newCloudModel(profile: profile)
            navigationController?.pushViewController(CloudModelEditorController(identifier: profile.id, presentAuthorizationOnAppear: presentAuth), animated: true)
        }

        func createAddModelMenuItems() -> [UIMenuElement] {
            let providersMenu = UIMenu(
                title: String(localized: "External Provider"), image: UIImage(systemName: "cloud"),
                children: CloudModelProviderPreset.all.map { preset in
                    UIAction(title: preset.name, image: nil) { [weak self] _ in
                        self?.openNewCloudModelEditor(profile: preset.makeCloudModel(deviceId: Storage.deviceId), presentAuth: true)
                    }
                },
            )
            let subscriptionsMenu = UIMenu(
                title: String(localized: "Use Existing Subscription"), image: UIImage(systemName: "person.crop.circle"),
                children: SubscriptionProvider.allCases.map { provider in
                    UIAction(title: provider.title, image: provider.page.icon) { [weak self] _ in
                        self?.navigationController?.pushViewController(SubscriptionSignInController(provider: provider), animated: true)
                    }
                },
            )
            return [
                inlineMenu("Cloud Model", [
                    menuAction("Empty Model", icon: "square.dashed") { [weak self] in self?.openNewCloudModelEditor() },
                    providersMenu,
                    subscriptionsMenu,
                ]),
                inlineMenu("Local Model", [
                    menuAction("Download Model", icon: "icloud.and.arrow.down") { [weak self] in
                        guard let self else { return }
                        guard MLX.GPU.isSupported else {
                            presentSettingAlert(title: "Unsupported", message: "Your device does not support MLX.", allowSimpleDispose: true)
                            return
                        }
                        navigationController?.pushViewController(HubModelDownloadController(), animated: true)
                    },
                ]),
                inlineMenu("Import Model", [menuAction("Import from File", icon: "arrow.down.doc") { [weak self] in
                    if let self { presentFilePicker(types: [.zip, UTType(LocalModel.packageTypeIdentifier) ?? .package, .propertyList, UTType(filenameExtension: "fdmodel") ?? .data], delegate: self, asCopy: true, title: "Import Model") }
                }]),
            ]
        }

        func createFilterMenuItems() -> [UIMenuElement] {
            [
                menuAction("Show Local Models", state: showLocalModels ? .on : .off) { [weak self] in self?.showLocalModels.toggle() },
                menuAction("Show Cloud Models", state: showCloudModels ? .on : .off) { [weak self] in self?.showCloudModels.toggle() },
            ]
        }

        fileprivate func indexPath(for itemID: MenuItemID) -> IndexPath? {
            let snapshot = dataSource.snapshot()
            for item in snapshot.itemIdentifiers where item.identifier == itemID.payload {
                if let indexPath = dataSource.indexPath(for: item) {
                    return indexPath
                }
            }
            return nil
        }
    }
}

extension SettingController.SettingContent.ModelController: UITableViewDelegate, UISearchControllerDelegate, UISearchBarDelegate, UIDocumentPickerDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        let controller: UIViewController = switch item.type {
        case .subscription: SubscriptionAccountController(accountID: item.identifier)
        case .local: LocalModelEditorController(identifier: item.identifier)
        case .cloud: CloudModelEditorController(identifier: item.identifier)
        }
        navigationController?.pushViewController(controller, animated: true)
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt _: IndexPath) -> UISwipeActionsConfiguration? {
        nil
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return menuHost.trailingSwipeActions { [weak self] in self?.menuSubject(for: item).map { ($0, MenuFacts()) } }
    }

    func tableView(_: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        menuHost.swipeWillOpen(identifier: dataSource.itemIdentifier(for: indexPath).map { .model($0.identifier) })
    }

    func tableView(_: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        menuHost.rowWasLetGo(identifier: indexPath.flatMap { dataSource.itemIdentifier(for: $0) }.map { .model($0.identifier) })
    }

    func tableView(_: UITableView, dragSessionDidEnd _: UIDragSession) {
        menuHost.rowWasLetGo()
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let item = dataSource.itemIdentifier(for: indexPath),
              let subject = menuSubject(for: item)
        else { return nil }
        return menuHost.contextMenuConfiguration(
            for: subject,
            id: .model(item.identifier),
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

    func searchBar(_: UISearchBar, textDidChange _: String) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(commitSearch), object: nil)
        perform(#selector(commitSearch), with: nil, afterDelay: 0.25)
    }

    @objc func commitSearch() { showOtherModels() }

    /// Cancelling empties the field without `textDidChange`.
    func didDismissSearchController(_: UISearchController) { updateDataSource() }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        urls.forEach { _ = $0.startAccessingSecurityScopedResource() }
        ModelManager.shared.importModels(at: urls, controller: self)
    }

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let item = dataSource.itemIdentifier(for: indexPath), item.type == .cloud,
              let model = ModelManager.shared.cloudModel(identifier: item.identifier)
        else { return [] }
        let dragItem = MenuHost.fileDragItem(
            typeIdentifier: "wiki.qaq.fdmodel",
            suggestedName: "Export-\(model.modelDisplayName.sanitizedFileName)\(model.auxiliaryIdentifier).fdmodel",
            localObject: model,
            encode: { try ModelManager.shared.exportCloudModelData(identifier: item.identifier) },
        )
        return dragItem.map { [$0] } ?? []
    }

    func tableView(_: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath _: IndexPath?) -> UITableViewDropProposal {
        guard session.localDragSession == nil else {
            return MenuHost.tableDropProposal(from: MenuDragDrop.propose(payload: .unsupported, destination: .modelList))
        }
        let payload: MenuDragPayload = session.hasItemsConforming(toTypeIdentifiers: Self.modelDropTypeIdentifiers)
            ? .modelFile
            : .unsupported
        return MenuHost.tableDropProposal(from: MenuDragDrop.propose(payload: payload, destination: .modelList))
    }

    func tableView(_: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard coordinator.session.localDragSession == nil else { return }
        let providers = coordinator.items.map(\.dragItem.itemProvider)
        MenuHost.enqueueDroppedFiles(
            providers: providers,
            typeIdentifiers: Self.modelDropTypeIdentifiers,
            fallbackExtension: "fdmodel",
        ) { [weak self] urls in
            guard let self else { return }
            await ModelMenuExecutor.importDroppedModelFiles(urls: urls, from: self)
        }
    }
}
