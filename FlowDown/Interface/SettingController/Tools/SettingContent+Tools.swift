import Combine
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

private let mcpFileUTType = UTType(filenameExtension: "fdmcp") ?? .data
private let mcpUTTypeIdentifier = UTType(filenameExtension: "fdmcp")?.identifier ?? "wiki.qaq.fdmcp"

private extension UITableViewCell {
    @discardableResult
    func installMarginRowWithSeparator(_ view: UIView) -> AutoLayoutMarginView {
        separatorInset = .zero
        selectionStyle = .none
        backgroundColor = .clear
        let margin = AutoLayoutMarginView(view)
        let separator = SeparatorView()
        contentView.addSubviews([margin, separator])
        margin.snp.makeConstraints { $0.top.leading.trailing.equalToSuperview() }
        separator.snp.makeConstraints { make in
            make.top.equalTo(margin.snp.bottom)
            make.leading.trailing.bottom.equalToSuperview()
            make.height.equalTo(1)
        }
        return margin
    }
}

extension SettingController.SettingContent {
    class ToolsController: SettingPageController {
        enum MCPListSection: Hashable { case main }
        enum MCPListItem: Hashable {
            case server(ModelContextServer.ID)
            case addServer
        }

        typealias MCPSnapshot = NSDiffableDataSourceSnapshot<MCPListSection, MCPListItem>

        /// Non-scrolling self-sized table so MCP server rows get native swipe-to-delete inside the stack page.
        let mcpTableView = MCPServerListView(frame: .zero, style: .plain)
        lazy var menuHost = MenuHost.makeMCPServerHost(viewController: self, screen: .mcpToolsRow)
        private var pendingServerIDs: [ModelContextServer.ID]?
        lazy var mcpDataSource: MCPDataSource = {
            let ds = MCPDataSource(tableView: mcpTableView) { [weak self] tableView, indexPath, item in
                switch item {
                case let .server(clientId):
                    let cell = tableView.dequeueReusableCell(withIdentifier: NSStringFromClass(MCPServerCell.self), for: indexPath)
                    cell.contentView.isUserInteractionEnabled = false
                    (cell as? MCPServerCell)?.configure(with: clientId)
                    if let self, let subject = MCPServerMenuExecutor.subject(for: clientId, allowSyntheticFallback: true) {
                        cell.accessibilityCustomActions = self.menuHost.accessibilityCustomActions(for: subject, facts: MenuFacts())
                    } else {
                        cell.accessibilityCustomActions = nil
                    }
                    return cell
                case .addServer:
                    let cell = tableView.dequeueReusableCell(withIdentifier: NSStringFromClass(AddMCPServerCell.self), for: indexPath)
                    if let cell = cell as? AddMCPServerCell, let self {
                        MenuHost.attachDeferredButtonMenu(to: cell.button, showsMenuAsPrimaryAction: true) { [weak self] in
                            self?.createAddClientMenuItems() ?? []
                        }
                    }
                    return cell
                }
            }
            ds.defaultRowAnimation = .fade
            return ds
        }()
        var mcpCancellables: Set<AnyCancellable> = []

        init() { super.init(title: "Tools") }

        static func mcpListItems(for serverIDs: [ModelContextServer.ID]) -> [MCPListItem] {
            serverIDs.isEmpty ? [.addServer] : serverIDs.map { .server($0) }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            let addItem = MenuHost.barButtonItem(
                title: String(localized: "Add MCP Server"),
                symbol: "plus",
                accessibilityLabel: String(localized: "Add MCP Server"),
                priority: .standard,
            ) { [weak self] in
                self?.createAddClientMenuItems() ?? []
            }
            navigationItem.rightBarButtonItem = addItem
            MCPService.shared.servers.combineLatest(MCPService.shared.enabledServerIDs).ensureMainThread()
                .sink { [weak self] servers, _ in self?.applyMCPServers(servers.map(\.id)) }
                .store(in: &mcpCancellables)
            MCPService.shared.secretStateChangedPublisher.ensureMainThread()
                .sink { [weak self] _ in self?.applyMCPServers(MCPService.shared.servers.value.map(\.id)) }
                .store(in: &mcpCancellables)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            MCPService.shared.updateFromDatabase()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // What was just added has to be in the list on the way back.
            menuHost.closeSwipe()
        }

        override func setupContentViews() {
            super.setupContentViews()
            addHeader("MCP Servers")
            mcpTableView.with {
                $0.register(MCPServerCell.self, forCellReuseIdentifier: NSStringFromClass(MCPServerCell.self))
                $0.register(AddMCPServerCell.self, forCellReuseIdentifier: NSStringFromClass(AddMCPServerCell.self))
                $0.isScrollEnabled = false
                $0.scrollsToTop = false
                $0.contentInsetAdjustmentBehavior = .never
                $0.backgroundColor = .clear
                $0.backgroundView = nil
                $0.separatorStyle = .none
                $0.cellLayoutMarginsFollowReadableWidth = false
                $0.sectionHeaderTopPadding = 0
                $0.rowHeight = UITableView.automaticDimension
                $0.estimatedRowHeight = 96
                $0.delegate = self
                $0.dragDelegate = self
                $0.dropDelegate = self
                $0.dragInteractionEnabled = true
            }
            _ = mcpDataSource
            menuHost.rowTable = mcpTableView
            applyMCPServers([])
            stackView.addArrangedSubview(mcpTableView)

            addHeader("Built-in Tools")
            addRow(ModelToolsManager.calendarToggle)
            addRow(ModelToolsManager.remindersToggle)
            ModelToolsManager.shared.configurableTools.forEach { addRow($0.createConfigurableObjectView()) }
            addFooter("These tools can only be used by models that support tool calls, and whether to use them is determined by the model.")

            addHeader("Authorization")
            addRow(ModelToolAuthorization.configurableObject.createView())
            addFooter("When this is off, tools run without asking, including ones that change your calendar or reminders. Reading web pages never asks.")
        }

        func applyMCPServers(_ serverIDs: [ModelContextServer.ID]) {
            if menuHost.isHoldingRow {
                let validIDs = Set(serverIDs)
                menuHost.dismissContextMenu(in: mcpTableView) { itemID in
                    validIDs.contains(itemID.payload)
                }
                let shouldSchedule = pendingServerIDs == nil
                pendingServerIDs = serverIDs
                if shouldSchedule {
                    menuHost.afterContextMenuCloses { [weak self] in
                        guard let self, let ids = pendingServerIDs else { return }
                        pendingServerIDs = nil
                        applyMCPServers(ids)
                    }
                }
                return
            }
            // This list is newer than the one that still waits.
            pendingServerIDs = nil

            let current = Set(mcpDataSource.snapshot().itemIdentifiers)
            var snapshot = MCPSnapshot()
            snapshot.appendSections([.main])
            snapshot.appendItems(Self.mcpListItems(for: serverIDs), toSection: .main)
            snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { current.contains($0) })
            let animated = mcpTableView.window != nil
            mcpDataSource.apply(snapshot, animatingDifferences: animated)
            if animated { UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) { self.view.layoutIfNeeded() } }
        }

        func createAddClientMenuItems() -> [UIMenuElement] {
            [
                inlineMenu("MCP Server", [menuAction("Create Server", icon: "plus") { [weak self] in
                    self?.navigationController?.pushViewController(MCPEditorController(clientId: MCPService.shared.create().id), animated: true)
                }]),
                inlineMenu("Import", [menuAction("Import from File", icon: "doc") { [weak self] in
                    if let self { presentFilePicker(types: [mcpFileUTType], delegate: self) }
                }]),
            ]
        }

        fileprivate func indexPath(for itemID: MenuItemID) -> IndexPath? {
            mcpDataSource.indexPath(for: .server(itemID.payload))
        }

        final class MCPServerListView: UITableView {
            override var contentSize: CGSize { didSet { if oldValue.height != contentSize.height { invalidateIntrinsicContentSize() } } }
            override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: contentSize.height) }
        }

        final class MCPDataSource: UITableViewDiffableDataSource<MCPListSection, MCPListItem> {
            override func tableView(_: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
                if case .server = itemIdentifier(for: indexPath) { return true }
                return false
            }
        }

        class MCPServerCell: UITableViewCell {
            private var timer: Timer?
            let configurableView = ConfigurableActionView(responseEverywhere: true) { _ in }
            var clientId: ModelContextServer.ID?

            override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
                super.init(style: style, reuseIdentifier: reuseIdentifier)
                installMarginRowWithSeparator(configurableView)
                let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in if let self, let clientId { configure(with: clientId) } }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) { fatalError() }
            deinit { timer?.invalidate() }
            override func prepareForReuse() {
                super.prepareForReuse()
                clientId = nil
                accessibilityCustomActions = nil
            }

            func configure(with clientId: ModelContextServer.ID) {
                self.clientId = clientId
                guard let client = MCPService.shared.server(with: clientId) else { return }
                configurableView.configure(icon: UIImage(systemName: "network") ?? UIImage())
                configurableView.configure(title: "\(client.displayName)")

                let isEnabled = MCPService.shared.isEnabled(for: clientId)
                let auth = MCPService.shared.authorizationState(for: clientId)
                let missingSecret = MCPService.shared.missingSecretMessage(forServer: clientId)
                let status: (String, UIColor) = if let missingSecret {
                    (missingSecret, .systemOrange)
                } else if isEnabled, client.connectionStatus != .connected, auth.needsSignIn {
                    (String(localized: "Sign-In Required"), .systemOrange)
                } else if isEnabled, client.connectionStatus != .connected, case .unsupported = auth {
                    (String(localized: "Authorization Required"), .systemRed)
                } else if isEnabled {
                    switch client.connectionStatus {
                    case .connected: (String(localized: "Connected"), UIColor(red: 65 / 255.0, green: 190 / 255.0, blue: 171 / 255.0, alpha: 1.0))
                    case .connecting: (String(localized: "Connecting..."), .systemOrange)
                    case .disconnected: (String(localized: "Disconnected"), .systemGray)
                    case .failed: (String(localized: "Connection Failed"), .systemRed)
                    }
                } else {
                    (String(localized: "Disabled"), .systemGray)
                }
                configurableView.iconView.tintColor = status.1
                // Transport and status on a single line, matching model rows.
                let desc = Self.formattedDescription([client.type.rawValue.uppercased(), status.0])
                configurableView.configure(description: "\(desc)")
            }

            static func formattedDescription(_ parts: [String]) -> String {
                parts.joinedWithLocalizedComma()
            }
        }

        final class AddMCPServerCell: UITableViewCell {
            let rowView = ConfigurableView()
            let button = UIButton(type: .custom)

            override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
                super.init(style: style, reuseIdentifier: reuseIdentifier)
                rowView.configure(icon: UIImage(systemName: "plus.circle"))
                rowView.configure(title: "Add MCP Server")
                rowView.iconView.tintColor = .accent
                rowView.titleLabel.textColor = .accent
                rowView.descriptionLabel.isHidden = true

                let margin = installMarginRowWithSeparator(rowView)
                margin.isUserInteractionEnabled = false
                margin.accessibilityElementsHidden = true
                contentView.addSubview(button)
                button.snp.makeConstraints { $0.edges.equalTo(margin) }
                button.showsMenuAsPrimaryAction = true
                button.accessibilityLabel = String(localized: "Add MCP Server")
                button.accessibilityTraits = .button
                button.addTarget(self, action: #selector(updateHighlight), for: .allTouchEvents)
                isAccessibilityElement = false
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) { fatalError() }

            @objc private func updateHighlight() {
                let highlighted = button.isHighlighted
                UIView.animate(withDuration: 0.1, delay: 0, options: .curveEaseOut) { self.rowView.alpha = highlighted ? 0.5 : 1 }
            }
        }
    }
}

extension SettingController.SettingContent.ToolsController: UITableViewDelegate, UIDocumentPickerDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard case let .server(clientId) = mcpDataSource.itemIdentifier(for: indexPath) else { return }
        navigationController?.pushViewController(MCPEditorController(clientId: clientId), animated: true)
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case let .server(clientId) = mcpDataSource.itemIdentifier(for: indexPath) else { return nil }
        return menuHost.trailingSwipeActions {
            MCPServerMenuExecutor.subject(for: clientId, allowSyntheticFallback: true).map { ($0, MenuFacts()) }
        }
    }

    func tableView(_: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        guard case let .server(clientId) = mcpDataSource.itemIdentifier(for: indexPath) else { return }
        menuHost.swipeWillOpen(identifier: .mcpServer(clientId))
    }

    func tableView(_: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        guard case let .server(clientId) = indexPath.flatMap({ mcpDataSource.itemIdentifier(for: $0) }) else { return menuHost.rowWasLetGo() }
        menuHost.rowWasLetGo(identifier: .mcpServer(clientId))
    }

    func tableView(_: UITableView, dragSessionDidEnd _: UIDragSession) {
        menuHost.rowWasLetGo()
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt _: IndexPath) -> UISwipeActionsConfiguration? { nil }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard case let .server(clientId) = mcpDataSource.itemIdentifier(for: indexPath),
              let subject = MCPServerMenuExecutor.subject(for: clientId)
        else { return nil }
        return menuHost.contextMenuConfiguration(
            for: subject,
            id: .mcpServer(clientId),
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
            urls: urls, progressTitle: "Importing MCP Servers",
            partialFailureMessage: { "\($0) servers imported successfully, \($1) failed." },
            successTitle: { "Imported \($0) servers." },
        ) { data in try await MainActor.run { _ = try MCPService.shared.importServer(from: data) } }
    }

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard case let .server(serverId) = mcpDataSource.itemIdentifier(for: indexPath),
              let server = MCPService.shared.server(with: serverId)
        else { return [] }
        let dragItem = MenuHost.fileDragItem(
            typeIdentifier: mcpUTTypeIdentifier,
            suggestedName: "\(server.exportBaseName.sanitizedFileName).fdmcp",
            localObject: serverId,
            encode: { try MCPService.shared.exportServerData(server) },
        )
        return dragItem.map { [$0] } ?? []
    }

    func tableView(_: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath _: IndexPath?) -> UITableViewDropProposal {
        guard session.localDragSession == nil else {
            return MenuHost.tableDropProposal(from: MenuDragDrop.propose(payload: .unsupported, destination: .mcpServerList))
        }
        let payload: MenuDragPayload = session.hasItemsConforming(toTypeIdentifiers: [mcpUTTypeIdentifier])
            ? .mcpServerFile
            : .unsupported
        let proposal = MenuDragDrop.propose(payload: payload, destination: .mcpServerList)
        if proposal.operation == .copy {
            return UITableViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath)
        }
        return MenuHost.tableDropProposal(from: proposal)
    }

    func tableView(_: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard coordinator.session.localDragSession == nil else { return }
        let providers = coordinator.items.map(\.dragItem.itemProvider)
        MenuHost.enqueueDroppedData(
            providers: providers,
            typeIdentifiers: [mcpUTTypeIdentifier, UTType.fileURL.identifier],
            label: "MCP server",
            onData: { _ = try MCPService.shared.importServer(from: $0) },
        )
    }
}
