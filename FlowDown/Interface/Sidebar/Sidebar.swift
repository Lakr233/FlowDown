import Combine
import SnapKit
import Storage
import UIKit

class Sidebar: UIView, NewChatButton.Delegate, SearchControllerOpenButton.Delegate {
    let brandingLabel = BrandingLabel().with {
        $0.font = .preferredFont(forTextStyle: .title3).bold
        #if DEBUG
            $0.text? += " 🐦"
            $0.sizeToFit()
        #endif
    }
    let newChatButton = NewChatButton()
    let searchButton = SearchControllerOpenButton()
    let settingButton = SettingButton()
    let selectButton = UIButton(type: .system).with {
        $0.setImage(UIImage(systemName: "checklist"), for: .normal)
        $0.tintColor = .label
        $0.imageView?.contentMode = .scaleAspectFit
        $0.accessibilityLabel = String(localized: "Select Conversations")
    }
    let conversationSelectionView = ConversationSelectionView()
    let syncIndicator = SidebarSyncLabel()

    let bottomBarContainer = UIView()
    let normalBottomBar = UIView()
    let batchActionBar = UIView().with {
        $0.isHidden = true
        $0.alpha = 0
    }
    let selectionCountLabel = UILabel().with {
        $0.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold)
        $0.textColor = .secondaryLabel
        $0.numberOfLines = 1
        $0.lineBreakMode = .byTruncatingTail
        $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    let selectAllButton = UIButton(type: .system).with {
        $0.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
        $0.tintColor = .label
        $0.setTitle(String(localized: "Select All"), for: .normal)
        $0.setContentHuggingPriority(.required, for: .horizontal)
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    let doneSelectingButton = UIButton(type: .system).with {
        $0.titleLabel?.font = .preferredFont(forTextStyle: .footnote).bold
        $0.tintColor = .accent
        $0.setTitle(String(localized: "Done"), for: .normal)
        $0.setContentHuggingPriority(.required, for: .horizontal)
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    let batchFavoriteButton = UIButton(type: .system).with {
        $0.setImage(UIImage(systemName: "star"), for: .normal)
        $0.tintColor = .label
        $0.accessibilityLabel = String(localized: "Favorite")
    }
    let batchExportButton = UIButton(type: .system).with {
        $0.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        $0.tintColor = .label
        $0.accessibilityLabel = String(localized: "Export Markdown")
    }
    let batchDeleteButton = UIButton(type: .system).with {
        $0.setImage(UIImage(systemName: "trash"), for: .normal)
        $0.tintColor = .systemRed
        $0.accessibilityLabel = String(localized: "Delete Conversations")
    }

    private let spacing: CGFloat = 16
    private var bottomBarHeightConstraint: Constraint?
    #if !targetEnvironment(macCatalyst)
        let topEdgeBlur = ProgressiveBlurView()
        private var listTopConstraint: Constraint?
    #endif

    init() {
        super.init(frame: .zero)
        #if targetEnvironment(macCatalyst)
            let (newChatView, newChatSize): (UIView, CGFloat) = (newChatButton, 32)
        #else
            let (newChatView, newChatSize) = (newChatButton.wrappedInFloatingButtonSurface(), FloatingChrome.buttonSize)
        #endif
        addSubview(conversationSelectionView)
        #if !targetEnvironment(macCatalyst)
            addSubview(topEdgeBlur)
        #endif
        [brandingLabel, newChatView, bottomBarContainer].forEach(addSubview)
        [normalBottomBar, batchActionBar].forEach(bottomBarContainer.addSubview)
        [settingButton, syncIndicator, selectButton, searchButton].forEach(normalBottomBar.addSubview)

        let batchHeaderRow = UIStackView(arrangedSubviews: [selectionCountLabel, UIView(), selectAllButton, doneSelectingButton]).with {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = 12
        }
        let batchButtonsRow = UIStackView(arrangedSubviews: [batchFavoriteButton, batchExportButton, batchDeleteButton]).with {
            $0.axis = .horizontal
            $0.distribution = .fillEqually
            $0.alignment = .fill
            $0.spacing = 8
        }
        let batchStack = UIStackView(arrangedSubviews: [batchHeaderRow, batchButtonsRow]).with {
            $0.axis = .vertical
            $0.spacing = 8
        }
        batchActionBar.addSubview(batchStack)

        newChatButton.delegate = self
        searchButton.delegate = self
        selectButton.addTarget(self, action: #selector(enterSelectionMode), for: .touchUpInside)
        selectAllButton.addTarget(self, action: #selector(toggleSelectAll), for: .touchUpInside)
        doneSelectingButton.addTarget(self, action: #selector(exitSelectionMode), for: .touchUpInside)
        batchFavoriteButton.addTarget(self, action: #selector(batchFavoriteTapped), for: .touchUpInside)
        batchExportButton.addTarget(self, action: #selector(batchExportTapped), for: .touchUpInside)
        batchDeleteButton.addTarget(self, action: #selector(batchDeleteTapped), for: .touchUpInside)

        conversationSelectionView.onSelectionStateChanged = { [weak self] isSelecting, selectedIDs in
            self?.updateSelectionUI(isSelecting: isSelecting, selectedIDs: selectedIDs)
        }

        brandingLabel.snp.makeConstraints { make in
            make.left.top.equalToSuperview()
            make.right.equalTo(newChatView.snp.left).offset(-spacing)
        }
        newChatView.snp.makeConstraints { make in
            make.right.equalToSuperview()
            make.size.equalTo(newChatSize)
            make.centerY.equalTo(brandingLabel)
        }
        bottomBarContainer.snp.makeConstraints { make in
            make.left.right.bottom.equalToSuperview()
            bottomBarHeightConstraint = make.height.equalTo(32).constraint
        }
        normalBottomBar.snp.makeConstraints { make in
            make.left.right.bottom.equalToSuperview()
            make.height.equalTo(32)
        }
        settingButton.snp.makeConstraints { make in
            make.left.bottom.equalToSuperview()
            make.size.equalTo(32)
        }
        searchButton.snp.makeConstraints { make in
            make.right.bottom.equalToSuperview()
            make.size.equalTo(32)
        }
        selectButton.snp.makeConstraints { make in
            make.right.equalTo(searchButton.snp.left).offset(-8)
            make.bottom.equalToSuperview()
            make.size.equalTo(32)
        }
        syncIndicator.snp.makeConstraints { make in
            make.bottom.equalToSuperview()
            make.left.equalTo(settingButton.snp.right).offset(8)
            make.right.equalTo(selectButton.snp.left).offset(-8)
            make.height.equalTo(32)
        }
        batchActionBar.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        batchStack.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        batchHeaderRow.snp.makeConstraints { make in
            make.height.equalTo(26)
        }
        batchButtonsRow.snp.makeConstraints { make in
            make.height.equalTo(34)
        }
        #if !targetEnvironment(macCatalyst)
            conversationSelectionView.tableView.contentInsetAdjustmentBehavior = .never
            FloatingChrome.configureTopEdge(of: conversationSelectionView.tableView)
        #endif
        conversationSelectionView.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                make.top.equalTo(brandingLabel.snp.bottom).offset(spacing)
            #else
                listTopConstraint = make.top.equalToSuperview().constraint
            #endif
            make.bottom.equalTo(bottomBarContainer.snp.top).offset(-spacing)
            make.left.right.equalToSuperview()
        }
        updateSelectionUI(isSelecting: false, selectedIDs: [])
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    #if !targetEnvironment(macCatalyst)
        override func layoutSubviews() {
            super.layoutSubviews()
            let overshoot = max(0, window.map { convert(bounds.origin, to: $0).y } ?? 0)
            let buttonBottom = newChatButton.convert(newChatButton.bounds, to: self).maxY
            if listTopConstraint?.layoutConstraints.first?.constant != -overshoot {
                listTopConstraint?.update(offset: -overshoot)
                setNeedsLayout()
            }
            let tableView = conversationSelectionView.tableView
            let topInset = overshoot + brandingLabel.frame.maxY + spacing
            if tableView.contentInset.top != topInset {
                let atTop = tableView.contentOffset.y <= -tableView.adjustedContentInset.top + 1
                tableView.contentInset.top = topInset
                tableView.verticalScrollIndicatorInsets.top = topInset
                if atTop { tableView.contentOffset.y = -topInset }
            }
            let frameInWindow = window.map { convert(bounds, to: $0) }
            let leading = max(0, frameInWindow?.minX ?? 0)
            let trailing = max(0, (window?.bounds.width ?? 0) - (frameInWindow?.maxX ?? 0))
            topEdgeBlur.layoutAsBarEdge(CGRect(
                x: -leading, y: -overshoot, width: leading + bounds.width + trailing,
                height: FloatingChrome.pageEdgeHeight(controlBottom: overshoot + buttonBottom),
            ))
        }
    #endif

    // MARK: - Selection Controls

    @objc private func enterSelectionMode() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        conversationSelectionView.setSelecting(true, animated: true)
    }

    @objc private func exitSelectionMode() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        conversationSelectionView.setSelecting(false, animated: true)
    }

    @objc private func toggleSelectAll() {
        let total = conversationSelectionView.displayedConversationIDs.count
        if total > 0, conversationSelectionView.selectedConversationIDs.count >= total {
            conversationSelectionView.deselectAll()
        } else {
            conversationSelectionView.selectAll()
        }
    }

    @objc private func batchFavoriteTapped() {
        conversationSelectionView.performBatchFavoriteToggle()
    }

    @objc private func batchExportTapped() {
        conversationSelectionView.performBatchExportMarkdown(anchor: batchExportButton)
    }

    @objc private func batchDeleteTapped() {
        conversationSelectionView.performBatchDelete()
    }

    private func updateSelectionUI(isSelecting: Bool, selectedIDs: Set<Conversation.ID>) {
        let count = selectedIDs.count
        let total = conversationSelectionView.displayedConversationIDs.count
        selectionCountLabel.text = String(localized: "\(count) Selected")
        let allSelected = total > 0 && count >= total
        selectAllButton.setTitle(allSelected ? String(localized: "Deselect All") : String(localized: "Select All"), for: .normal)
        selectAllButton.isEnabled = total > 0

        let refs = conversationSelectionView.selectedConversationRefs
        let writable = refs.filter { !$0.isFailedMigrationReadOnly }
        let allWritableFavorited = !writable.isEmpty && writable.allSatisfy(\.isFavorite)
        batchFavoriteButton.isEnabled = !writable.isEmpty
        batchFavoriteButton.setImage(UIImage(systemName: allWritableFavorited ? "star.slash" : "star"), for: .normal)
        batchFavoriteButton.accessibilityLabel = allWritableFavorited ? String(localized: "Unfavorite") : String(localized: "Favorite")

        let hasNonEmpty = refs.contains { !$0.isEmpty }
        batchExportButton.isEnabled = hasNonEmpty
        batchDeleteButton.isEnabled = count > 0

        let targetHeight: CGFloat = isSelecting ? 68 : 32
        let needsBarSwap = (batchActionBar.isHidden == isSelecting)
        bottomBarHeightConstraint?.update(offset: targetHeight)

        guard needsBarSwap else { return }
        if isSelecting {
            batchActionBar.isHidden = false
            batchActionBar.alpha = 0
        } else {
            normalBottomBar.isHidden = false
            normalBottomBar.alpha = 0
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.normalBottomBar.alpha = isSelecting ? 0 : 1
            self.batchActionBar.alpha = isSelecting ? 1 : 0
            self.layoutIfNeeded()
        } completion: { _ in
            let active = self.conversationSelectionView.isSelecting
            self.normalBottomBar.isHidden = active
            self.batchActionBar.isHidden = !active
            self.normalBottomBar.alpha = active ? 0 : 1
            self.batchActionBar.alpha = active ? 1 : 0
        }
    }

    func newChatDidCreated(_ identifier: Conversation.ID) {
        if conversationSelectionView.isSelecting {
            conversationSelectionView.setSelecting(false, animated: true)
        }
        ChatSelection.shared.select(identifier, options: [.collapseSidebar, .focusEditor])
    }

    func searchButtonDidTap() {
        if let existing = parentViewController?.presentedViewController as? ConversationSearchController {
            existing.contentController.searchField.becomeFirstResponder()
            return
        }
        let controller = ConversationSearchController { id in
            if let id { ChatSelection.shared.select(id, options: [.collapseSidebar]) }
        }
        parentViewController?.present(controller, animated: !controller.usesFloatingPanel)
    }
}

class SidebarSyncLabel: UIView {
    private static let formatter = RelativeDateTimeFormatter().with { $0.unitsStyle = .short }
    let textLabel = AnimatedTextLabel().with {
        $0.font = .preferredFont(forTextStyle: .caption1)
        $0.textColor = .secondaryLabel
        $0.alpha = 0.5
        $0.textAlignment = .center
        $0.clipsToBounds = true
    }
    var cancellables = Set<AnyCancellable>()

    init() {
        super.init(frame: .zero)
        addSubview(textLabel)
        textLabel.snp.makeConstraints { $0.edges.equalToSuperview() }
        for delay in [0.1, 1.0] {
            NotificationCenter.default.publisher(for: SyncEngine.SyncStatusChanged)
                .delay(for: .seconds(delay), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateSyncStatus() }
                .store(in: &cancellables)
        }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateSyncStatus() {
        guard !ConversationSessionManager.usesConversationFile() else {
            textLabel.text = ""
            return
        }
        if SyncEngine.isSynchronizing {
            textLabel.text = String(localized: "Syncing with iCloud")
        } else if let date = SyncEngine.LastSyncDate,
                  // Offset by -1s so RelativeDateTimeFormatter never shows "in 0 sec".
                  let dateText = Self.formatter.string(for: date.addingTimeInterval(-1))
        {
            textLabel.text = String(localized: "Last synced \(dateText)")
        }
        scheduleTextDismissal()
    }

    func scheduleTextDismissal() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(dismissText), object: nil)
        perform(#selector(dismissText), with: nil, afterDelay: 3.0)
    }

    @objc func dismissText() { textLabel.text = "" }
}
