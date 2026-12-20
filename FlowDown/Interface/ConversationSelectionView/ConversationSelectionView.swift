import Combine
import Foundation
import SnapKit
import Storage
import UIKit

private final class GroundedTableView: UITableView {
    @objc var allowsHeaderViewsToFloat: Bool { false }
    @objc var allowsFooterViewsToFloat: Bool { false }
}

class ConversationSelectionView: UIView, UITableViewDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    /// When true (production default), an empty conversation list automatically creates an initial conversation.
    /// Unit tests may temporarily set this to false so the host app's background sidebar does not spawn chats
    /// asynchronously after `eraseAllData()`.
    @MainActor static var autoCreatesInitialConversationWhenEmpty = true
    static let favoriteSectionDate = Date(timeIntervalSince1970: -1)

    let tableView: UITableView
    let dataSource: UITableViewDiffableDataSource<Date, Conversation.ID>
    /// Shown while the 6.0 launch prepares the data area and lists conversation files (step 3, commit 3.5).
    let loadingIndicator = UIActivityIndicatorView(style: .medium).with {
        $0.hidesWhenStopped = true
        $0.isUserInteractionEnabled = false
    }
    /// Subtle top progress banner shown while 6.0 background migration converts legacy conversations (step 3, commit 7).
    let migrationProgressBanner = MigrationProgressBannerView().with {
        $0.isHidden = true
    }
    var cancellables: Set<AnyCancellable> = []
    private(set) var isSelecting = false
    private(set) var selectedConversationIDs: Set<Conversation.ID> = []
    var onSelectionStateChanged: ((_ isSelecting: Bool, _ selectedIDs: Set<Conversation.ID>) -> Void)?

    private(set) lazy var menuHost: MenuHost = MenuHost.makeConversationHost(
        viewControllerProvider: { [weak self] in self?.parentViewController },
        place: MenuPlace(screen: .sidebarRow),
        anchorViewProvider: { [weak self] in self?.pendingExportAnchor ?? self?.tableView },
        onExitMultiSelect: { [weak self] in self?.setSelecting(false, animated: true) },
    )

    /// Last selection scrolled to, so list refreshes do not yank the user's scroll position.
    private var lastRevealedSelection: Conversation.ID?
    private var waitingForListing = false
    private var waitingForTransition = false
    private var hasPendingContextMenuRefresh = false
    private var multiSelectContextAnchorID: Conversation.ID?
    private weak var pendingExportAnchor: UIView?

    init() {
        tableView = GroundedTableView(frame: .zero, style: .plain).with {
            $0.register(Cell.self, forCellReuseIdentifier: "Cell")
            $0.separatorStyle = .none
            $0.selectionFollowsFocus = true
            $0.allowsMultipleSelectionDuringEditing = true
            $0.dragInteractionEnabled = true
            $0.tintColor = .accent
            $0.backgroundColor = .clear
            $0.showsVerticalScrollIndicator = false
            $0.sectionHeaderTopPadding = 0
            $0.sectionHeaderHeight = UITableView.automaticDimension
        }
        weak var owner: ConversationSelectionView?
        dataSource = .init(tableView: tableView) { tv, indexPath, id in
            let cell = tv.dequeueReusableCell(withIdentifier: "Cell", for: indexPath) as! Cell
            cell.use(ConversationManager.shared.conversation(identifier: id))
            cell.accessibilityActionsProvider = { [weak cell] in
                guard let owner, let convID = cell?.conversationIdentifier else { return [] }
                if owner.isSelecting {
                    guard owner.selectedConversationIDs.contains(convID) else { return [] }
                    return owner.batchAccessibilityCustomActions()
                }
                return owner.accessibilityCustomActions(for: convID)
            }
            return cell
        }.with { $0.defaultRowAnimation = .fade }

        super.init(frame: .zero)
        owner = self
        tableView.delegate = self
        tableView.dragDelegate = self
        tableView.dropDelegate = self
        addSubview(tableView)
        addSubview(loadingIndicator)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        loadingIndicator.snp.makeConstraints { $0.center.equalToSuperview() }
        updateDataSource()

        Publishers.CombineLatest(ConversationManager.shared.conversations, ChatSelection.shared.selection)
            .debounce(for: .milliseconds(16), scheduler: DispatchQueue.main)
            .ensureMainThread()
            .sink { [weak self] _, selection in self?.reconcileSelection(selection.identifier) }
            .store(in: &cancellables)

        migrationProgressBanner.onTap = { [weak self] in
            guard let presenter = self?.parentViewController else { return }
            MigrationFlow.present(from: presenter, entry: .progress)
        }
        applyMigrationProgress(DataAreaMigrationCoordinator.shared.progress.value)
        DataAreaMigrationCoordinator.shared.progress
            .ensureMainThread()
            .sink { [weak self] progress in self?.applyMigrationProgress(progress) }
            .store(in: &cancellables)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        menuHost.viewController = parentViewController
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if tableView.tableHeaderView === migrationProgressBanner {
            layoutMigrationProgressBanner()
        }
    }

    // MARK: - Multi-Select State & Batch Actions

    var displayedConversationIDs: [Conversation.ID] {
        dataSource.snapshot().itemIdentifiers
    }

    var selectedConversationRefs: [MenuConversationRef] {
        displayedConversationIDs
            .filter { selectedConversationIDs.contains($0) }
            .compactMap { ConversationManager.shared.conversation(identifier: $0) }
            .map { MenuConversationRef.from(conversation: $0) }
    }

    func setSelecting(_ selecting: Bool, animated: Bool = true) {
        let changed = isSelecting != selecting
        isSelecting = selecting
        menuHost.place.isSelecting = selecting
        if !selecting {
            selectedConversationIDs.removeAll()
            multiSelectContextAnchorID = nil
        }
        if tableView.isEditing != selecting {
            tableView.setEditing(selecting, animated: animated)
        }
        if selecting {
            for path in tableView.indexPathsForSelectedRows ?? [] {
                if let id = dataSource.itemIdentifier(for: path), !selectedConversationIDs.contains(id) {
                    tableView.deselectRow(at: path, animated: false)
                }
            }
        } else {
            restoreSingleSelection(ChatSelection.shared.latestSelection.identifier)
        }
        if changed {
            onSelectionStateChanged?(isSelecting, selectedConversationIDs)
        }
    }

    func selectAll() {
        guard isSelecting else { return }
        let allIDs = displayedConversationIDs
        selectedConversationIDs = Set(allIDs)
        for id in allIDs {
            if let path = dataSource.indexPath(for: id) {
                tableView.selectRow(at: path, animated: false, scrollPosition: .none)
            }
        }
        onSelectionStateChanged?(isSelecting, selectedConversationIDs)
    }

    func deselectAll() {
        guard isSelecting else { return }
        selectedConversationIDs.removeAll()
        for path in tableView.indexPathsForSelectedRows ?? [] {
            tableView.deselectRow(at: path, animated: false)
        }
        onSelectionStateChanged?(isSelecting, selectedConversationIDs)
    }

    func performBatchFavoriteToggle() {
        let refs = selectedConversationRefs
        guard !refs.isEmpty else { return }
        let plan = MenuPlanner.plan(
            subject: .conversations(refs),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts.forConversations(refs),
        )
        guard let item = plan.sections.flatMap({ $0 }).compactMap({ node -> MenuPlanItem? in
            guard case let .item(planItem) = node,
                  planItem.action == .favoriteConversation || planItem.action == .unfavoriteConversation
            else { return nil }
            return planItem
        }).first else { return }
        menuHost.execute(item, subject: .conversations(refs))
    }

    func performBatchExportMarkdown(anchor: UIView? = nil) {
        let refs = selectedConversationRefs
        guard !refs.isEmpty else { return }
        let plan = MenuPlanner.plan(
            subject: .conversations(refs),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts.forConversations(refs),
        )
        guard let item = plan.sections.flatMap({ $0 }).compactMap({ node -> MenuPlanItem? in
            guard case let .item(planItem) = node,
                  planItem.action == .exportConversationMarkdown
            else { return nil }
            return planItem
        }).first else { return }
        pendingExportAnchor = anchor
        menuHost.execute(item, subject: .conversations(refs))
        pendingExportAnchor = nil
    }

    func performBatchDelete() {
        let refs = selectedConversationRefs
        guard !refs.isEmpty else { return }
        let plan = MenuPlanner.plan(
            subject: .conversations(refs),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts.forConversations(refs),
        )
        guard let item = plan.sections.flatMap({ $0 }).compactMap({ node -> MenuPlanItem? in
            guard case let .item(planItem) = node,
                  planItem.action == .deleteConversations
            else { return nil }
            return planItem
        }).first else { return }
        menuHost.execute(item, subject: .conversations(refs))
    }

    func accessibilityCustomActions(for id: Conversation.ID) -> [UIAccessibilityCustomAction] {
        guard let conv = ConversationManager.shared.conversation(identifier: id) else { return [] }
        let ref = MenuConversationRef.from(conversation: conv)
        return menuHost.accessibilityCustomActions(
            for: .conversation(ref),
            facts: MenuFacts.forConversation(conv),
        )
    }

    func batchAccessibilityCustomActions() -> [UIAccessibilityCustomAction] {
        let refs = selectedConversationRefs
        guard !refs.isEmpty else { return [] }
        return menuHost.accessibilityCustomActions(
            for: .conversations(refs),
            facts: MenuFacts.forConversations(refs),
        )
    }

    // MARK: - Migration Progress & Data Source

    func applyMigrationProgress(_ progress: MigrationProgress) {
        let shouldShow = ConversationSessionManager.usesConversationFile()
            && progress.phase == .conversations
            && progress.total > 0
        guard shouldShow else {
            migrationProgressBanner.isHidden = true
            if tableView.tableHeaderView === migrationProgressBanner {
                tableView.tableHeaderView = nil
            }
            return
        }
        migrationProgressBanner.apply(progress)
        migrationProgressBanner.isHidden = false
        layoutMigrationProgressBanner()
        if tableView.tableHeaderView !== migrationProgressBanner {
            tableView.tableHeaderView = migrationProgressBanner
        }
    }

    private func layoutMigrationProgressBanner() {
        let width = max(tableView.bounds.width, bounds.width, 240)
        let targetSize = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = migrationProgressBanner.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        )
        let newFrame = CGRect(x: 0, y: 0, width: width, height: max(fitted.height, 36))
        if migrationProgressBanner.frame != newFrame {
            migrationProgressBanner.frame = newFrame
            if tableView.tableHeaderView === migrationProgressBanner {
                tableView.tableHeaderView = migrationProgressBanner
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    private func reconcileSelection(_ identifier: Conversation.ID?) {
        updateDataSource()
        guard !isSelecting, !menuHost.isShowingContextMenu else { return }
        Logger.ui.debugFile("ConversationSelectionView received global selection: \(identifier ?? "nil")")
        restoreSingleSelection(identifier)
    }

    private func restoreSingleSelection(_ identifier: Conversation.ID?) {
        Set(tableView.indexPathsForSelectedRows ?? []).forEach { tableView.deselectRow(at: $0, animated: false) }
        if let identifier, let indexPath = dataSource.indexPath(for: identifier) {
            let visible = tableView.indexPathsForVisibleRows?.contains(indexPath) ?? false
            let shouldReveal = !visible && identifier != lastRevealedSelection
            lastRevealedSelection = identifier
            tableView.selectRow(at: indexPath, animated: false, scrollPosition: shouldReveal ? .middle : .none)
        } else if dataSource.numberOfSections(in: tableView) > 0, dataSource.tableView(tableView, numberOfRowsInSection: 0) > 0 {
            let first = IndexPath(row: 0, section: 0)
            let visible = tableView.indexPathsForVisibleRows?.contains(first) ?? false
            tableView.selectRow(at: first, animated: false, scrollPosition: visible ? .none : .middle)
            if let replacement = Self.replacementSelection(
                for: identifier,
                displayed: dataSource.snapshot().itemIdentifiers,
                isAvailable: { ConversationManager.shared.conversation(identifier: $0) != nil },
            ) { ChatSelection.shared.select(replacement) }
        }
    }

    private func reapplyMultiSelection(for itemIdentifiers: [Conversation.ID]) {
        let liveSet = Set(itemIdentifiers)
        let pruned = selectedConversationIDs.intersection(liveSet)
        selectedConversationIDs = pruned
        for path in tableView.indexPathsForSelectedRows ?? [] {
            if let id = dataSource.itemIdentifier(for: path), !pruned.contains(id) {
                tableView.deselectRow(at: path, animated: false)
            }
        }
        for id in pruned {
            if let path = dataSource.indexPath(for: id) {
                tableView.selectRow(at: path, animated: false, scrollPosition: .none)
            }
        }
        onSelectionStateChanged?(isSelecting, selectedConversationIDs)
    }

    func updateDataSource() {
        // Freeze list updates while a context menu is presented so cells never shift underneath the preview.
        if menuHost.isShowingContextMenu {
            let liveIDs = Set(ConversationManager.shared.conversations.value.keys)
            menuHost.dismissContextMenu(in: tableView) { [weak self] openID in
                switch openID.kind {
                case "conversation":
                    return liveIDs.contains(openID.payload)
                case "conversations":
                    guard let self else { return false }
                    return !selectedConversationIDs.isDisjoint(with: liveIDs)
                default:
                    return true
                }
            }
            if !hasPendingContextMenuRefresh {
                hasPendingContextMenuRefresh = true
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self else { return }
                    hasPendingContextMenuRefresh = false
                    reconcileSelection(ChatSelection.shared.latestSelection.identifier)
                }
            }
            return
        }

        // While the launch opens the data area / lists conversation files (step 3, commit 3.5) OR a serialized
        // data-area switch / erase / delete / reset is running (step 3, commit 6.1), show the loading indicator
        // and fill the list once ready without spuriously auto-creating a placeholder conversation.
        let isListing = ConversationManager.shared.isListingConversationFiles
        let isTransitioning = DataAreaSwitchCoordinator.shared.isTransitioning
        if isListing || isTransitioning {
            if dataSource.snapshot().numberOfItems > 0 {
                dataSource.apply(NSDiffableDataSourceSnapshot(), animatingDifferences: false)
            }
            loadingIndicator.startAnimating()
            if isListing, !waitingForListing {
                waitingForListing = true
                ConversationManager.shared.whenConversationFilesListed { [weak self] in
                    guard let self else { return }
                    waitingForListing = false
                    updateDataSource()
                }
            }
            if isTransitioning, !waitingForTransition {
                waitingForTransition = true
                DataAreaSwitchCoordinator.shared.whenTransitionFinished { [weak self] in
                    guard let self else { return }
                    waitingForTransition = false
                    updateDataSource()
                }
            }
            return
        }
        loadingIndicator.stopAnimating()
        let list = ConversationManager.shared.conversations.value.values
        guard !list.isEmpty else {
            if Self.autoCreatesInitialConversationWhenEmpty {
                _ = ConversationManager.shared.initialConversation()
            } else if dataSource.snapshot().numberOfItems > 0 {
                dataSource.apply(NSDiffableDataSourceSnapshot(), animatingDifferences: false)
            }
            if isSelecting {
                reapplyMultiSelection(for: [])
            }
            return
        }

        let orderedIDs = MenuCommands.sidebarOrderedIdentifiers(list)
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        var snapshot = NSDiffableDataSourceSnapshot<Date, Conversation.ID>()
        var sectionEntries: [(Date, [Conversation.ID])] = []
        for id in orderedIDs {
            guard let conv = byID[id] else { continue }
            let sectionDate = conv.isFavorite
                ? Self.favoriteSectionDate
                : Calendar.current.startOfDay(for: conv.creation)
            if let lastIndex = sectionEntries.indices.last, sectionEntries[lastIndex].0 == sectionDate {
                sectionEntries[lastIndex].1.append(id)
            } else {
                sectionEntries.append((sectionDate, [id]))
            }
        }
        var dateSections: [Date] = []
        for (sectionDate, ids) in sectionEntries {
            snapshot.appendSections([sectionDate])
            snapshot.appendItems(ids, toSection: sectionDate)
            if sectionDate != Self.favoriteSectionDate {
                dateSections.append(sectionDate)
            }
        }
        if dataSource.snapshot().sectionIdentifiers.count == 1, dateSections.count > 1 {
            snapshot.reloadSections(dateSections)
        }
        dataSource.apply(snapshot, animatingDifferences: true)
        if isSelecting {
            reapplyMultiSelection(for: snapshot.itemIdentifiers)
        }

        Task { @MainActor [weak self] in
            guard let self, !menuHost.isShowingContextMenu else { return }
            var current = dataSource.snapshot()
            let visibleIDs = (tableView.indexPathsForVisibleRows ?? []).compactMap { self.dataSource.itemIdentifier(for: $0) }
            guard !visibleIDs.isEmpty else { return }
            current.reconfigureItems(visibleIDs)
            dataSource.apply(current, animatingDifferences: true)
            if isSelecting {
                reapplyMultiSelection(for: current.itemIdentifiers)
            }
        }
    }

    static func replacementSelection(for selected: Conversation.ID?, displayed: [Conversation.ID], isAvailable: (Conversation.ID) -> Bool) -> Conversation.ID? {
        guard let selected, !isAvailable(selected), let first = displayed.first, isAvailable(first) else { return nil }
        return first
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let items = dataSource.snapshot().itemIdentifiers
        var resolved = false
        for press in presses {
            guard let key = press.key, key.modifierFlags.contains(.command), key.charactersIgnoringModifiers.count == 1,
                  let digit = Int(key.charactersIgnoringModifiers), items.indices.contains(digit - 1)
            else { continue }
            ChatSelection.shared.select(items[digit - 1])
            resolved = true
        }
        if !resolved { super.pressesBegan(presses, with: event) }
    }

    // MARK: - UITableViewDelegate (Selection, Multi-Select, Context Menus & Swipes)

    func tableView(_: UITableView, shouldBeginMultipleSelectionInteractionAt _: IndexPath) -> Bool {
        true
    }

    func tableView(_: UITableView, didBeginMultipleSelectionInteractionAt _: IndexPath) {
        if !isSelecting {
            setSelecting(true, animated: true)
        }
    }

    func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if isSelecting {
            selectedConversationIDs.insert(id)
            onSelectionStateChanged?(isSelecting, selectedConversationIDs)
            return
        }
        Logger.ui.debugFile("ConversationSelectionView didSelectRowAt: \(id)")
        ChatSelection.shared.select(id, options: [.collapseSidebar])
    }

    func tableView(_: UITableView, didDeselectRowAt indexPath: IndexPath) {
        guard isSelecting, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        selectedConversationIDs.remove(id)
        onSelectionStateChanged?(isSelecting, selectedConversationIDs)
    }

    func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        if isSelecting {
            guard selectedConversationIDs.contains(id) else { return nil }
            let refs = selectedConversationRefs
            guard !refs.isEmpty else { return nil }
            multiSelectContextAnchorID = id
            return menuHost.contextMenuConfiguration(
                for: .conversations(refs),
                id: .conversations(refs.map(\.id)),
                facts: { MenuFacts.forConversations(refs) },
            )
        }
        guard let conv = ConversationManager.shared.conversation(identifier: id) else { return nil }
        let ref = MenuConversationRef.from(conversation: conv)
        return menuHost.contextMenuConfiguration(
            for: .conversation(ref),
            id: .conversation(conv.id),
            facts: { MenuFacts.forConversation(conv) },
        )
    }

    func tableView(
        _ tableView: UITableView,
        previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        targetedPreview(for: configuration, in: tableView)
    }

    func tableView(
        _ tableView: UITableView,
        previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        targetedPreview(for: configuration, in: tableView)
    }

    func tableView(
        _: UITableView,
        willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator _: (any UIContextMenuInteractionAnimating)?,
    ) {
        menuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    func tableView(
        _: UITableView,
        willEndContextMenuInteraction _: UIContextMenuConfiguration,
        animator _: (any UIContextMenuInteractionAnimating)?,
    ) {
        menuHost.contextMenuWillEnd()
    }

    private func targetedPreview(
        for configuration: UIContextMenuConfiguration,
        in tableView: UITableView,
    ) -> UITargetedPreview? {
        MenuPreview.targetedPreview(
            for: configuration,
            in: tableView,
            cornerRadius: 12,
            backgroundColor: .secondarySystemBackground,
        ) { [weak self] itemID in
            guard let self else { return nil }
            switch itemID.kind {
            case "conversation":
                return dataSource.indexPath(for: itemID.payload)
            case "conversations":
                if let anchor = multiSelectContextAnchorID, let path = dataSource.indexPath(for: anchor) {
                    return path
                }
                return selectedConversationIDs.first.flatMap { self.dataSource.indexPath(for: $0) }
            default:
                return nil
            }
        }
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isSelecting,
              let id = dataSource.itemIdentifier(for: indexPath),
              let conv = ConversationManager.shared.conversation(identifier: id)
        else { return nil }
        let ref = MenuConversationRef.from(conversation: conv)
        return menuHost.trailingSwipeActions(for: .conversation(ref), facts: MenuFacts.forConversation(conv))
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isSelecting,
              let id = dataSource.itemIdentifier(for: indexPath),
              let conv = ConversationManager.shared.conversation(identifier: id)
        else { return nil }
        let ref = MenuConversationRef.from(conversation: conv)
        return menuHost.leadingSwipeActions(for: .conversation(ref), facts: MenuFacts.forConversation(conv))
    }

    // MARK: - UITableViewDragDelegate & UITableViewDropDelegate

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return [] }
        if isSelecting, selectedConversationIDs.contains(id) {
            let orderedSelected = displayedConversationIDs.filter { selectedConversationIDs.contains($0) }
            return menuHost.dragItems(for: orderedSelected)
        }
        return menuHost.dragItems(for: [id])
    }

    func tableView(_: UITableView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point _: CGPoint) -> [UIDragItem] {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return [] }
        let existing = Set(session.items.compactMap { ($0.localObject as? MenuLocalConversationDrag)?.conversationID })
        guard !existing.contains(id) else { return [] }
        return menuHost.dragItems(for: [id])
    }

    func tableView(_ tableView: UITableView, dragPreviewParametersForRowAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = tableView.cellForRow(at: indexPath) else { return nil }
        return MenuPreview.dragParameters(for: cell, cornerRadius: 12)
    }

    func tableView(_: UITableView, canHandle session: UIDropSession) -> Bool {
        MenuHost.sidebarDropPayload(for: session) != .unsupported
    }

    func dropDestination(for indexPath: IndexPath?, payload: MenuDragPayload) -> MenuDropDestination {
        let sections = dataSource.snapshot().sectionIdentifiers
        if let indexPath, sections.indices.contains(indexPath.section) {
            return sections[indexPath.section] == Self.favoriteSectionDate
                ? .sidebarFavoriteSection
                : .sidebarRegularSection
        }
        if case .conversations = payload {
            return .sidebarRegularSection
        }
        return .sidebarNewChat
    }

    func tableView(_: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UITableViewDropProposal {
        let payload = MenuHost.sidebarDropPayload(for: session)
        let destination = dropDestination(for: destinationIndexPath, payload: payload)
        let proposal = MenuDragDrop.propose(payload: payload, destination: destination)
        return MenuHost.tableDropProposal(from: proposal)
    }

    func tableView(_: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        let payload = MenuHost.sidebarDropPayload(for: coordinator.session)
        let destination = dropDestination(for: coordinator.destinationIndexPath, payload: payload)
        let proposal = MenuDragDrop.propose(payload: payload, destination: destination)
        switch payload {
        case let .conversations(ids) where proposal.operation == .move:
            let toFavorite = destination == .sidebarFavoriteSection
            MenuHost.applySidebarConversationDrop(ids: ids, toFavorite: toFavorite)
        case .externalText, .externalImages:
            guard proposal.operation == .copy else { return }
            MenuHost.handleSidebarExternalDrop(providers: coordinator.session.items.map(\.itemProvider))
        default:
            break
        }
    }

    func tableView(_: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let sections = dataSource.snapshot().sectionIdentifiers
        guard sections.count > 1 else { return nil }
        let header = UIView()
        let label = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .caption1)
            $0.textColor = .secondaryLabel
            $0.text = sections[section].timeIntervalSince1970 < 0 ? String(localized: "Favorite") : Self.sectionDateFormatter.string(from: sections[section])
        }
        header.addSubview(label)
        label.snp.makeConstraints { make in
            make.left.right.equalToSuperview()
            make.top.bottom.equalToSuperview().inset(8)
        }
        return header
    }

    private static let sectionDateFormatter = DateFormatter().with {
        $0.dateStyle = .medium
        $0.locale = .current
    }

    final class MigrationProgressBannerView: UIView {
        var onTap: (() -> Void)?
        let label = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.textColor = .secondaryLabel
            $0.numberOfLines = 1
            $0.lineBreakMode = .byTruncatingTail
        }
        let progressView = UIProgressView(progressViewStyle: .default).with {
            $0.tintColor = .accent
            $0.trackTintColor = .tertiarySystemFill
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = true
            isAccessibilityElement = true
            accessibilityTraits = .button
            let stack = UIStackView(arrangedSubviews: [label, progressView]).with {
                $0.axis = .vertical
                $0.spacing = 6
            }
            addSubview(stack)
            stack.snp.makeConstraints { make in
                make.edges.equalToSuperview().inset(UIEdgeInsets(top: 8, left: 20, bottom: 8, right: 20))
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            addGestureRecognizer(tap)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

        @objc func handleTap() {
            onTap?()
        }

        func apply(_ progress: MigrationProgress) {
            let shownCompleted = min(progress.completed, progress.total)
            let text = String(
                format: String(localized: "Updating conversations (%1$d/%2$d)"),
                shownCompleted,
                progress.total,
            )
            label.text = text
            accessibilityLabel = text
            progressView.progress = Float(progress.fractionCompleted)
        }
    }

    class Cell: UITableViewCell {
        let iconView = UIImageView().with {
            $0.contentMode = .scaleAspectFit
            $0.image = UIImage(systemName: "doc.text")
            $0.tintColor = .accent
            $0.snp.makeConstraints { $0.width.height.equalTo(28) }
        }
        let titleLabel = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .body)
            $0.textColor = .label
        }
        /// Shown beneath `titleLabel` while a conversation's package is downloading from iCloud (step 3, commit 4).
        let subtitleLabel = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .caption1)
            $0.textColor = .secondaryLabel
            $0.isHidden = true
        }
        private(set) var conversationIdentifier: Conversation.ID?
        var accessibilityActionsProvider: (() -> [UIAccessibilityCustomAction])?

        override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
            get { accessibilityActionsProvider?() }
            set { super.accessibilityCustomActions = newValue }
        }

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            backgroundColor = .clear
            selectedBackgroundView = UIView().with {
                $0.backgroundColor = .accent.withAlphaComponent(0.15)
                $0.layer.cornerRadius = 12
                $0.layer.cornerCurve = .continuous
            }
            multipleSelectionBackgroundView = UIView().with {
                $0.backgroundColor = .accent.withAlphaComponent(0.12)
                $0.layer.cornerRadius = 12
                $0.layer.cornerCurve = .continuous
            }
            let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).with {
                $0.axis = .vertical
                $0.spacing = 2
            }
            let stack = UIStackView(arrangedSubviews: [iconView, textStack]).with {
                $0.spacing = 12
                $0.alignment = .center
            }
            contentView.addSubview(stack)
            stack.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(horizontal: 24, vertical: 16)) }
            #if targetEnvironment(macCatalyst)
                contentView.backgroundColor = .accent.withAlphaComponent(0.001)
            #endif
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

        override func prepareForReuse() {
            super.prepareForReuse()
            accessibilityActionsProvider = nil
        }

        func use(_ conv: Conversation?) {
            conversationIdentifier = conv?.id
            titleLabel.text = conv?.title
            let isDownloading = conv.map { ConversationManager.shared.isConversationDownloading($0.id) } ?? false
            subtitleLabel.text = isDownloading ? String(localized: "Downloading from iCloud") : nil
            subtitleLabel.isHidden = !isDownloading
            if isDownloading, conv?.icon.isEmpty ?? true {
                iconView.image = UIImage(systemName: "icloud.and.arrow.down")
            } else {
                iconView.image = conv?.interfaceImage ?? UIImage(systemName: "doc.text")
            }
        }
    }
}
