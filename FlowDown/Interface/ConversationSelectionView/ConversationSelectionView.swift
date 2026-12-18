import Combine
import Foundation
import SnapKit
import Storage
import UIKit

private final class GroundedTableView: UITableView {
    @objc var allowsHeaderViewsToFloat: Bool { false }
    @objc var allowsFooterViewsToFloat: Bool { false }
}

class ConversationSelectionView: UIView, UITableViewDelegate {
    /// When true (production default), an empty conversation list automatically creates an initial conversation.
    /// Unit tests may temporarily set this to false so the host app's background sidebar does not spawn chats
    /// asynchronously after `eraseAllData()`.
    @MainActor static var autoCreatesInitialConversationWhenEmpty = true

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
    /// Last selection scrolled to, so list refreshes do not yank the user's scroll position.
    private var lastRevealedSelection: Conversation.ID?
    private var waitingForListing = false
    private var waitingForTransition = false

    init() {
        tableView = GroundedTableView(frame: .zero, style: .plain).with {
            $0.register(Cell.self, forCellReuseIdentifier: "Cell")
            $0.separatorStyle = .none
            $0.selectionFollowsFocus = true
            $0.backgroundColor = .clear
            $0.showsVerticalScrollIndicator = false
            $0.sectionHeaderTopPadding = 0
            $0.sectionHeaderHeight = UITableView.automaticDimension
        }
        dataSource = .init(tableView: tableView) { tv, indexPath, id in
            let cell = tv.dequeueReusableCell(withIdentifier: "Cell", for: indexPath) as! Cell
            cell.use(ConversationManager.shared.conversation(identifier: id))
            return cell
        }.with { $0.defaultRowAnimation = .fade }

        super.init(frame: .zero)
        tableView.delegate = self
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

        applyMigrationProgress(DataAreaMigrationCoordinator.shared.progress.value)
        DataAreaMigrationCoordinator.shared.progress
            .ensureMainThread()
            .sink { [weak self] progress in self?.applyMigrationProgress(progress) }
            .store(in: &cancellables)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if tableView.tableHeaderView === migrationProgressBanner {
            layoutMigrationProgressBanner()
        }
    }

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
        Logger.ui.debugFile("ConversationSelectionView received global selection: \(identifier ?? "nil")")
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

    func updateDataSource() {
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
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Date, Conversation.ID>()
        let favorited = list.filter(\.isFavorite)
        if !favorited.isEmpty {
            let favoriteSection = Date(timeIntervalSince1970: -1)
            snapshot.appendSections([favoriteSection])
            snapshot.appendItems(favorited.map(\.id), toSection: favoriteSection)
        }
        let byDate = Dictionary(grouping: list.filter { !$0.isFavorite }) { Calendar.current.startOfDay(for: $0.creation) }
        let sortedDates = byDate.keys.sorted(by: >)
        for date in sortedDates {
            snapshot.appendSections([date])
            if let items = byDate[date] { snapshot.appendItems(items.map(\.id), toSection: date) }
        }
        if dataSource.snapshot().sectionIdentifiers.count == 1, sortedDates.count > 1 { snapshot.reloadSections(sortedDates) }
        dataSource.apply(snapshot, animatingDifferences: true)

        Task { @MainActor [self] in
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems((tableView.indexPathsForVisibleRows ?? []).compactMap { dataSource.itemIdentifier(for: $0) })
            dataSource.apply(snapshot, animatingDifferences: true)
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

    func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        Logger.ui.debugFile("ConversationSelectionView didSelectRowAt: \(id)")
        ChatSelection.shared.select(id, options: [.collapseSidebar])
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let duplicate = UIContextualAction(style: .normal, title: nil) { _, _, done in
            if let copyId = ConversationManager.shared.duplicateConversation(identifier: id) { ChatSelection.shared.select(copyId, options: [.collapseSidebar]) }
            done(true)
        }.with { $0.image = UIImage(systemName: "doc.on.doc") }
        let delete = UIContextualAction(style: .destructive, title: nil) { [weak self] _, _, done in
            guard let self else {
                done(false)
                return
            }
            let ids = dataSource.snapshot().itemIdentifiers
            let index = ids.firstIndex(of: id)
            let isSelected = tableView.indexPathForSelectedRow == indexPath
            ConversationManager.shared.deleteConversation(identifier: id)
            Task { @MainActor in
                if isSelected, let index, let nextId = ids.dropFirst(index + 1).first ?? ids.prefix(index).last { ChatSelection.shared.select(nextId) }
                done(true)
            }
        }.with { $0.image = UIImage(systemName: "trash") }
        let isFailedReadOnly = DataAreaMigrationCoordinator.shared.isFailedConversation(id)
        let actions = isFailedReadOnly ? [delete] : [delete, duplicate]
        return UISwipeActionsConfiguration(actions: actions).with { $0.performsFirstActionWithFullSwipe = true }
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath),
              !DataAreaMigrationCoordinator.shared.isFailedConversation(id),
              let conv = ConversationManager.shared.conversation(identifier: id)
        else { return nil }
        let isFavorite = conv.isFavorite
        let action = UIContextualAction(style: .normal, title: nil) { _, _, done in
            ConversationManager.shared.editConversation(identifier: id) { $0.update(\.isFavorite, to: !isFavorite) }
            done(true)
        }.with {
            $0.image = UIImage(systemName: isFavorite ? "star.slash" : "star")
            $0.backgroundColor = .systemYellow
        }
        return UISwipeActionsConfiguration(actions: [action]).with { $0.performsFirstActionWithFullSwipe = true }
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
            let stack = UIStackView(arrangedSubviews: [label, progressView]).with {
                $0.axis = .vertical
                $0.spacing = 6
            }
            addSubview(stack)
            stack.snp.makeConstraints { make in
                make.edges.equalToSuperview().inset(UIEdgeInsets(top: 8, left: 20, bottom: 8, right: 20))
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

        func apply(_ progress: MigrationProgress) {
            let shownCompleted = min(progress.completed, progress.total)
            label.text = String(
                format: String(localized: "Updating conversations (%1$d/%2$d)"),
                shownCompleted,
                progress.total,
            )
            progressView.progress = Float(progress.fractionCompleted)
        }
    }

    class Cell: UITableViewCell, UIContextMenuInteractionDelegate {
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
        private var conversationIdentifier: Conversation.ID?

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            backgroundColor = .clear
            selectedBackgroundView = UIView().with {
                $0.backgroundColor = .accent.withAlphaComponent(0.15)
                $0.layer.cornerRadius = 12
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
            contentView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didSelectCell)))
            #if targetEnvironment(macCatalyst)
                contentView.backgroundColor = .accent.withAlphaComponent(0.001)
            #endif
            contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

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

        func contextMenuInteraction(_: UIContextMenuInteraction, configurationForMenuAtLocation _: CGPoint) -> UIContextMenuConfiguration? {
            guard let id = conversationIdentifier else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                self.flatMap { ConversationManager.shared.menu(forConversation: id, view: $0) }
            }
        }

        @objc func didSelectCell() {
            guard let id = conversationIdentifier else { return }
            Logger.ui.debugFile("did select conversation cell: \(id)")
            ChatSelection.shared.select(id, options: [.collapseSidebar])
        }
    }
}
