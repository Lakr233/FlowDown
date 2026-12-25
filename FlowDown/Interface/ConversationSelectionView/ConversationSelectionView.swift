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
    /// When true (production default), an empty conversation list automatically creates an initial conversation, and the first
    /// one is opened when none is selected.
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
    var cancellables: Set<AnyCancellable> = []

    private(set) lazy var menuHost: MenuHost = MenuHost.makeConversationHost(
        viewControllerProvider: { [weak self] in self?.parentViewController },
        place: MenuPlace(screen: .sidebarRow),
        anchorViewProvider: { [weak self] in self?.tableView },
    )

    /// Last selection scrolled to, so list refreshes do not yank the user's scroll position.
    private var lastRevealedSelection: Conversation.ID?
    private var waitingForListing = false
    private var waitingForTransition = false
    /// What waits until the held row is let go: the whole list, or only the rows whose generating state changed.
    private var hasPendingRefresh = false
    private var pendingExecutingReconfigureIDs: Set<Conversation.ID> = []
    private var isWaitingForHeldRow = false
    /// The conversation that was open when a row was swiped open.
    private var selectionAtSwipe: Conversation.ID?
    private var lastExecutingSessionIDs: Set<Conversation.ID> = []
    /// Number of full snapshot rebuilds (`updateDataSource`), exposed for incremental-update tests.
    private(set) var fullRebuildCount = 0
    /// Optional test hook invoked when the diffable data source configures a cell for an identifier.
    var onCellConfigured: ((Conversation.ID) -> Void)?
    /// True while a listing or data-area transition runs and the rows shown before it are kept as they are.
    private(set) var isHoldingRows = false
    /// The conversations behind the rows last applied, so rows kept during a listing or transition still draw their
    /// title and icon while the manager's list is being rebuilt.
    private(set) var listedConversations: [Conversation.ID: Conversation] = [:]
    /// What each listed row last showed: only a row that shows something else is configured again.
    private var shownRows: [Conversation.ID: RowContent] = [:]
    /// The rows configured again by the last update (tests).
    private(set) var lastReconfiguredIDs: [Conversation.ID] = []

    struct RowContent: Equatable {
        let title: String
        let icon: Data
        let status: SidebarConversationRowStatus?

        @MainActor
        init(_ conversation: Conversation) {
            title = conversation.title
            icon = conversation.icon
            status = SidebarConversationRowStatus.current(for: conversation.id)
        }
    }

    /// Conversation IDs whose generating state changed (started or stopped) between two executing sets.
    static func changedExecutingIdentifiers(
        previous: Set<Conversation.ID>,
        current: Set<Conversation.ID>,
    ) -> Set<Conversation.ID> {
        previous.symmetricDifference(current)
    }

    enum ListRefresh: Equatable {
        /// Keep the rows on screen untouched (a listing or transition is running and rows are already shown).
        case holdRows
        /// Nothing is shown yet and the list is not ready: show the loading indicator.
        case showLoading
        /// Apply the live list as a diff (only changed rows move or update).
        case apply
    }

    /// What `updateDataSource` does with the list: while it is being rebuilt (`isBusy`), rows already shown are never
    /// cleared (the sidebar must not go blank during sync or migration catch-up).
    static func listRefresh(isBusy: Bool, displayedCount: Int) -> ListRefresh {
        guard isBusy else { return .apply }
        return displayedCount > 0 ? .holdRows : .showLoading
    }

    init() {
        tableView = GroundedTableView(frame: .zero, style: .plain).with {
            $0.register(Cell.self, forCellReuseIdentifier: "Cell")
            $0.separatorStyle = .none
            $0.selectionFollowsFocus = true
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
            let conversation = ConversationManager.shared.conversation(identifier: id) ?? owner?.listedConversations[id]
            cell.use(conversation)
            // A row is also drawn without a new list: when it scrolls in, or when a reply starts or ends.
            if let conversation { owner?.shownRows[id] = RowContent(conversation) }
            cell.accessibilityActionsProvider = { [weak cell] in
                guard let owner, let convID = cell?.conversationIdentifier else { return [] }
                return owner.accessibilityCustomActions(for: convID)
            }
            owner?.onCellConfigured?(id)
            return cell
        }.with { $0.defaultRowAnimation = .fade }

        super.init(frame: .zero)
        owner = self
        tableView.delegate = self
        tableView.dragDelegate = self
        tableView.dropDelegate = self
        menuHost.rowTable = tableView
        addSubview(tableView)
        addSubview(loadingIndicator)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        loadingIndicator.snp.makeConstraints { $0.center.equalToSuperview() }
        updateDataSource()
        #if DEBUG
            SidebarRowStatusPreview.seedIfNeeded()
        #endif

        Publishers.CombineLatest(ConversationManager.shared.conversations, ChatSelection.shared.selection)
            .debounce(for: .milliseconds(16), scheduler: DispatchQueue.main)
            .ensureMainThread()
            // What arrives here is a moment old: another conversation may have been opened since.
            .sink { [weak self] _ in self?.reconcileSelection(ChatSelection.shared.latestSelection.identifier) }
            .store(in: &cancellables)
        // A download iCloud refused (or that recovered) turns its row's dot red (or back): the visible rows are
        // reconfigured with it.
        ConversationDownloadFailures.shared.install()
        ConversationDownloadFailures.shared.changed
            .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.reconcileSelection(ChatSelection.shared.latestSelection.identifier) }
            .store(in: &cancellables)
        // Generating conversations show a static blue dot; only rows whose execution state changed are reconfigured.
        lastExecutingSessionIDs = ConversationSessionManager.shared.executingSessionsPublisher.value
        ConversationSessionManager.shared.executingSessionsPublisher
            .removeDuplicates()
            .ensureMainThread()
            .sink { [weak self] _ in
                self?.reconcileExecutingSessions(ConversationSessionManager.shared.executingSessionsPublisher.value)
            }
            .store(in: &cancellables)
    }

    private func reconcileExecutingSessions(_ executingIDs: Set<Conversation.ID>) {
        let changed = Self.changedExecutingIdentifiers(previous: lastExecutingSessionIDs, current: executingIDs)
        lastExecutingSessionIDs = executingIDs
        guard !changed.isEmpty else { return }
        if menuHost.isHoldingRow {
            pendingExecutingReconfigureIDs.formUnion(changed)
            catchUpAfterHeldRow()
            return
        }
        reconfigureExecutingRows(changed)
    }

    /// One change brings everything that waited, whatever the row was held by.
    private func catchUpAfterHeldRow() {
        guard !isWaitingForHeldRow else { return }
        isWaitingForHeldRow = true
        menuHost.afterContextMenuCloses { [weak self] in
            guard let self else { return }
            isWaitingForHeldRow = false
            if hasPendingRefresh {
                reconcileSelection(ChatSelection.shared.latestSelection.identifier)
            } else {
                let pending = pendingExecutingReconfigureIDs
                pendingExecutingReconfigureIDs.removeAll()
                reconfigureExecutingRows(pending)
            }
        }
    }

    private func reconfigureExecutingRows(_ changedIDs: Set<Conversation.ID>) {
        guard !changedIDs.isEmpty else { return }
        var snapshot = dataSource.snapshot()
        let affected = changedIDs.filter { snapshot.indexOfItem($0) != nil }
        guard !affected.isEmpty else { return }
        snapshot.reconfigureItems(Array(affected))
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        menuHost.viewController = parentViewController
        if window == nil {
            menuHost.closeSwipe()
            menuHost.rowWasLetGo()
        }
    }

    func accessibilityCustomActions(for id: Conversation.ID) -> [UIAccessibilityCustomAction] {
        guard let conv = ConversationManager.shared.conversation(identifier: id) else { return [] }
        let ref = MenuConversationRef.from(conversation: conv)
        return menuHost.accessibilityCustomActions(
            for: .conversation(ref),
            facts: MenuFacts.forConversation(conv),
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    private func reconcileSelection(_ identifier: Conversation.ID?) {
        updateDataSource()
        selectOpenConversation(identifier)
    }

    private func selectOpenConversation(_ identifier: Conversation.ID?) {
        // Rows held during a listing or transition keep their selection; it is restored once the list is whole.
        guard !menuHost.isHoldingRow, !isHoldingRows else { return }
        Logger.ui.debugFile("ConversationSelectionView received global selection: \(identifier.map(SyncLog.id) ?? "nil")")
        // The temporary id of a conversation that has arrived has no row any more, the conversation has.
        let arrived = identifier.flatMap { ConversationManager.shared.files.arrivedConversationId(for: $0) }
        if let arrived { ChatSelection.shared.select(arrived) }
        restoreSingleSelection(arrived ?? identifier)
    }

    private func restoreSingleSelection(_ identifier: Conversation.ID?) {
        if let identifier, let indexPath = dataSource.indexPath(for: identifier) {
            let visible = tableView.indexPathsForVisibleRows?.contains(indexPath) ?? false
            let shouldReveal = !visible && identifier != lastRevealedSelection
            lastRevealedSelection = identifier
            selectOnly(indexPath, scrollPosition: shouldReveal ? .middle : .none)
        } else if dataSource.numberOfSections(in: tableView) > 0, dataSource.tableView(tableView, numberOfRowsInSection: 0) > 0 {
            let first = IndexPath(row: 0, section: 0)
            let visible = tableView.indexPathsForVisibleRows?.contains(first) ?? false
            selectOnly(first, scrollPosition: visible ? .none : .middle)
            // Also with none selected: the row is highlighted, and no chat would be open next to it.
            if identifier != nil || Self.autoCreatesInitialConversationWhenEmpty, let replacement = Self.replacementSelection(
                for: identifier,
                displayed: dataSource.snapshot().itemIdentifiers,
                isAvailable: { ConversationManager.shared.conversation(identifier: $0) != nil },
            ) { ChatSelection.shared.select(replacement) }
        }
    }

    /// A row that is selected already is left alone: it would be drawn twice for every change anywhere in the list.
    private func selectOnly(_ indexPath: IndexPath, scrollPosition: UITableView.ScrollPosition) {
        let selected = tableView.indexPathsForSelectedRows ?? []
        guard selected != [indexPath] || scrollPosition != .none else { return }
        selected.forEach { tableView.deselectRow(at: $0, animated: false) }
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: scrollPosition)
    }

    func updateDataSource() {
        // Freeze list updates while a row is held so cells never shift underneath the menu, the swipe buttons or the drag.
        if menuHost.isHoldingRow {
            hasPendingRefresh = true
            catchUpAfterHeldRow()
            let liveIDs = Set(ConversationManager.shared.conversations.value.keys)
            let isMenuOpen = menuHost.isShowingContextMenu
            menuHost.dismissContextMenu(in: tableView) { openID in
                switch openID.kind {
                case "conversation":
                    // The swipe buttons find a conversation that has arrived meanwhile.
                    return liveIDs.contains(openID.payload)
                        || !isMenuOpen && ConversationManager.shared.files.arrivedConversationId(for: openID.payload) != nil
                default:
                    return true
                }
            }
            // Another conversation opened from elsewhere has to be shown as the open one.
            if menuHost.openSwipeID != nil, selectionAtSwipe != ChatSelection.shared.latestSelection.identifier {
                menuHost.closeSwipe()
            }
            return
        }
        hasPendingRefresh = false
        pendingExecutingReconfigureIDs.removeAll()

        // While the launch opens the data area / lists conversation files (step 3, commit 3.5) OR a serialized
        // data-area switch / erase / delete / reset / migration catch-up is running (step 3, commit 6.1), the list
        // being published is not whole. Rows already shown stay exactly as they are (never cleared, reloaded or
        // reordered); an empty list shows the loading indicator. Either way it is filled in place once ready,
        // without spuriously auto-creating a placeholder conversation.
        let isListing = ConversationManager.shared.isListingConversationFiles
        // An empty list also waits for what is being moved into it.
        let isEmpty = ConversationManager.shared.conversations.value.isEmpty
        let isTransitioning = isEmpty ? DataAreaSwitchCoordinator.shared.mayFillList : DataAreaSwitchCoordinator.shared.isReplacingArea
        if isListing || isTransitioning {
            switch Self.listRefresh(isBusy: true, displayedCount: dataSource.snapshot().numberOfItems) {
            case .holdRows:
                isHoldingRows = true
                loadingIndicator.stopAnimating()
            default:
                isHoldingRows = false
                loadingIndicator.startAnimating()
            }
            if isListing, !waitingForListing {
                waitingForListing = true
                ConversationManager.shared.whenConversationFilesListed { [weak self] in
                    guard let self else { return }
                    waitingForListing = false
                    reconcileSelection(ChatSelection.shared.latestSelection.identifier)
                }
            }
            if isTransitioning, !waitingForTransition {
                waitingForTransition = true
                let refresh: @MainActor @Sendable () -> Void = { [weak self] in
                    guard let self else { return }
                    waitingForTransition = false
                    reconcileSelection(ChatSelection.shared.latestSelection.identifier)
                }
                if isEmpty {
                    DataAreaSwitchCoordinator.shared.whenListIsFilled(refresh)
                } else {
                    DataAreaSwitchCoordinator.shared.whenAreaReplaced(refresh)
                }
            }
            return
        }
        isHoldingRows = false
        loadingIndicator.stopAnimating()
        let list = ConversationManager.shared.conversations.value.values
        guard !list.isEmpty else {
            if Self.autoCreatesInitialConversationWhenEmpty {
                _ = ConversationManager.shared.initialConversation()
            } else if dataSource.snapshot().numberOfItems > 0 {
                shownRows.removeAll()
                dataSource.apply(NSDiffableDataSourceSnapshot(), animatingDifferences: false)
            }
            return
        }

        let orderedIDs = MenuCommands.sidebarOrderedIdentifiers(list)
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        listedConversations = byID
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
        var sectionByID: [Conversation.ID: Date] = [:]
        for (sectionDate, ids) in sectionEntries {
            snapshot.appendSections([sectionDate])
            snapshot.appendItems(ids, toSection: sectionDate)
            for id in ids { sectionByID[id] = sectionDate }
            if sectionDate != Self.favoriteSectionDate {
                dateSections.append(sectionDate)
            }
        }
        let shown = dataSource.snapshot()
        var reloadedSections: Set<Date> = []
        if shown.sectionIdentifiers.count == 1, dateSections.count > 1 {
            snapshot.reloadSections(dateSections)
            reloadedSections = Set(dateSections)
        }
        let rows = byID.mapValues(RowContent.init)
        let changedIDs = orderedIDs.filter { id in shownRows[id].map { $0 != rows[id] } ?? false }
        shownRows = rows
        let isAsShown = shown.itemIdentifiers == orderedIDs && shown.sectionIdentifiers == snapshot.sectionIdentifiers
            && snapshot.sectionIdentifiers.allSatisfy { shown.numberOfItems(inSection: $0) == snapshot.numberOfItems(inSection: $0) }
        // The list is published for every change anywhere, most of them change nothing here.
        guard !isAsShown || !changedIDs.isEmpty else { return }
        lastReconfiguredIDs = changedIDs
        let toReconfigure = reloadedSections.isEmpty ? changedIDs : changedIDs.filter { id in
            sectionByID[id].map { !reloadedSections.contains($0) } ?? true
        }
        if !toReconfigure.isEmpty {
            snapshot.reconfigureItems(toReconfigure)
        }
        fullRebuildCount += 1
        // While hundreds of conversations are updated the rows would never stop moving. A row its own button removes goes
        // as always.
        let isMigrating = DataAreaMigrationCoordinator.shared.progress.value.isMigrating
        dataSource.apply(snapshot, animatingDifferences: !isMigrating || menuHost.isSwipeDone)
    }

    static func replacementSelection(for selected: Conversation.ID?, displayed: [Conversation.ID], isAvailable: (Conversation.ID) -> Bool) -> Conversation.ID? {
        if let selected, isAvailable(selected) { return nil }
        guard let first = displayed.first, isAvailable(first) else { return nil }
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

    // MARK: - UITableViewDelegate (Selection, Context Menus & Swipes)

    func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        Logger.ui.debugFile("ConversationSelectionView didSelectRowAt: \(SyncLog.id(id))")
        ChatSelection.shared.select(id, options: [.collapseSidebar])
    }

    func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        guard let conv = ConversationManager.shared.conversation(identifier: id) else { return nil }
        var ref = MenuConversationRef.from(conversation: conv)
        // Long-press shows why the row has a status dot, as the menu header under the title.
        ref.statusReason = SidebarConversationRowStatus.current(for: id)?.reason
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
            default:
                return nil
            }
        }
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return menuHost.trailingSwipeActions { Self.swipedRow(id) }
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return menuHost.leadingSwipeActions { Self.swipedRow(id) }
    }

    /// The conversation of a row as it is now, under its own id when it has arrived since the row was made.
    private static func swipedRow(_ id: Conversation.ID) -> (subject: MenuSubject, facts: MenuFacts)? {
        let manager = ConversationManager.shared
        guard let conv = manager.conversation(identifier: manager.files.arrivedConversationId(for: id) ?? id) else { return nil }
        return (.conversation(.from(conversation: conv)), .forConversation(conv))
    }

    func tableView(_: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        selectionAtSwipe = ChatSelection.shared.latestSelection.identifier
        menuHost.swipeWillOpen(identifier: dataSource.itemIdentifier(for: indexPath).map(MenuItemID.conversation))
    }

    func tableView(_: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        menuHost.rowWasLetGo(identifier: indexPath.flatMap { dataSource.itemIdentifier(for: $0) }.map(MenuItemID.conversation))
        // UIKit cleared the selection when the buttons came out, and still works on the row now.
        DispatchQueue.main.async { [weak self] in
            self?.selectOpenConversation(ChatSelection.shared.latestSelection.identifier)
        }
    }

    // MARK: - UITableViewDragDelegate & UITableViewDropDelegate

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return [] }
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

    func tableView(_: UITableView, dragSessionDidEnd _: UIDragSession) {
        menuHost.rowWasLetGo()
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
        /// Small round dot at the row's trailing edge: blue while generating a reply or running tools, gray while the
        /// package downloads from iCloud, red when it could not be downloaded or read, hidden for normal rows. Its
        /// reason shows on hover (tool tip), as the context menu title on long-press, and in the row's accessibility value.
        let statusDot = UIView().with {
            $0.layer.cornerRadius = ConversationSelectionView.Cell.statusDotSize / 2
            $0.isHidden = true
            $0.isUserInteractionEnabled = false
            $0.isAccessibilityElement = false
        }
        static let statusDotSize: CGFloat = 8
        static let statusDotSpacing: CGFloat = 8
        private var titleTrailingToRow: Constraint?
        private var titleTrailingToDot: Constraint?
        private(set) var conversationIdentifier: Conversation.ID?
        private(set) var rowStatus: SidebarConversationRowStatus?
        private var toolTipInteraction: UIToolTipInteraction?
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
            // Title and dot share one line: the dot is pinned to the row's trailing edge (same x on every row,
            // vertically centered) and the title truncates before it. Without a dot the title uses the full width.
            let titleRow = UIView()
            titleRow.addSubview(titleLabel)
            titleRow.addSubview(statusDot)
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleLabel.snp.makeConstraints { make in
                make.leading.top.bottom.equalToSuperview()
                titleTrailingToRow = make.trailing.equalToSuperview().constraint
                titleTrailingToDot = make.trailing.equalTo(statusDot.snp.leading).offset(-Self.statusDotSpacing).constraint
            }
            titleTrailingToDot?.deactivate()
            statusDot.snp.makeConstraints { make in
                make.trailing.equalToSuperview()
                make.centerY.equalToSuperview()
                make.size.equalTo(Self.statusDotSize)
            }
            let stack = UIStackView(arrangedSubviews: [iconView, titleRow]).with {
                $0.spacing = 12
                $0.alignment = .center
            }
            contentView.addSubview(stack)
            stack.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(horizontal: 24, vertical: 16)) }
            let toolTip = UIToolTipInteraction()
            toolTip.isEnabled = false
            contentView.addInteraction(toolTip)
            toolTipInteraction = toolTip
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

        override func setSelected(_ selected: Bool, animated: Bool) {
            super.setSelected(selected, animated: animated)
            statusDot.backgroundColor = rowStatus?.dotColor
        }

        override func setHighlighted(_ highlighted: Bool, animated: Bool) {
            super.setHighlighted(highlighted, animated: animated)
            statusDot.backgroundColor = rowStatus?.dotColor
        }

        func use(_ conv: Conversation?) {
            use(conv, status: conv.flatMap { SidebarConversationRowStatus.current(for: $0.id) })
        }

        func use(_ conv: Conversation?, status: SidebarConversationRowStatus?) {
            conversationIdentifier = conv?.id
            titleLabel.text = conv?.title
            apply(status: status)
            if case .problem = status {
                iconView.image = UIImage(systemName: "doc.text")
            } else if status == .downloading, conv?.icon.isEmpty ?? true {
                iconView.image = UIImage(systemName: "icloud.and.arrow.down")
            } else {
                iconView.image = conv?.interfaceImage ?? UIImage(systemName: "doc.text")
            }
            accessibilityLabel = conv?.title
        }

        private func apply(status: SidebarConversationRowStatus?) {
            rowStatus = status
            statusDot.isHidden = status == nil
            if status == nil {
                titleTrailingToDot?.deactivate()
                titleTrailingToRow?.activate()
            } else {
                titleTrailingToRow?.deactivate()
                titleTrailingToDot?.activate()
            }
            statusDot.backgroundColor = status?.dotColor
            toolTipInteraction?.defaultToolTip = status?.reason
            toolTipInteraction?.isEnabled = status != nil
            accessibilityValue = status?.reason
        }
    }
}
