import GameController
import SnapKit
import Storage
import UIKit

class SearchContentController: UIViewController, UITextFieldDelegate, UITableViewDelegate, UITableViewDataSource, KeyboardNavigationDelegate {
    static let maxFloatingPanelHeight: CGFloat = 472

    let isFloatingPanel: Bool
    var onPreferredHeightChange: ((CGFloat) -> Void)?
    let searchField = SpotlightSearchField()
    let clearButton = UIButton(type: .system)
    let tableView = UITableView(frame: .zero, style: .plain)
    let statusView = UIView()
    let statusTitleLabel = UILabel()
    let statusSubtitleLabel = UILabel()

    private let callback: ConversationSearchController.SearchCallback
    private let recentConversationsProvider: () -> [ConversationSearchResult]
    private let searchConversationsProvider: (String) -> [ConversationSearchResult]
    private let searchQueue = DispatchQueue(label: "SearchContentController.searchQueue", qos: .userInitiated)
    private var hasDeliveredCallback = false
    private var currentSearchToken = UUID()
    private var keyboardObserverTokens: [NSObjectProtocol] = []
    private var hasPendingMenuRefresh = false
    private(set) lazy var menuHost: MenuHost = MenuHost.makeConversationHost(
        viewController: self,
        place: MenuPlace(screen: .searchResultRow),
        anchorViewProvider: { [weak self] in self?.tableView },
        onSelectConversation: { [weak self] id in self?.dismissPanel(selecting: id) },
        onDidMutateConversations: { [weak self] in self?.scheduleRefreshAfterMenuMutation() },
    )

    var searchResults: [ConversationSearchResult] = [] {
        didSet {
            currentSearchToken = UUID()
            focusedIndexPath = searchResults.isEmpty ? nil : IndexPath(row: 0, section: 0)
            updateStatusView()
            tableView.reloadData()
            onPreferredHeightChange?(preferredPanelHeight)
        }
    }

    var focusedIndexPath: IndexPath? {
        didSet { Logger.ui.debugFile("highlightedIndex updated: \(String(describing: focusedIndexPath))") }
    }

    var currentQueryText: String { searchField.text ?? "" }
    var trimmedQueryText: String { currentQueryText.trimmingCharacters(in: .whitespacesAndNewlines) }
    var preferredPanelHeight: CGFloat { searchResults.isEmpty ? 148.5 : min(Self.maxFloatingPanelHeight, 64.5 + CGFloat(searchResults.count) * 54) }

    var showsShortcutBadges: Bool {
        #if targetEnvironment(macCatalyst)
            true
        #else
            isFloatingPanel || (UIDevice.current.userInterfaceIdiom != .phone && GCKeyboard.coalesced != nil)
        #endif
    }

    init(
        callback: @escaping ConversationSearchController.SearchCallback,
        isFloatingPanel: Bool = false,
        recentConversationsProvider: @escaping () -> [ConversationSearchResult] = { ConversationManager.shared.recentConversations() },
        searchConversationsProvider: @escaping (String) -> [ConversationSearchResult] = { ConversationManager.shared.searchConversations(query: $0) },
    ) {
        self.callback = callback
        self.isFloatingPanel = isFloatingPanel
        self.recentConversationsProvider = recentConversationsProvider
        self.searchConversationsProvider = searchConversationsProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { keyboardObserverTokens.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = isFloatingPanel ? .clear : .background
        setupViews()
        keyboardObserverTokens = [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.tableView.reloadData() }
            }
        }
        clearButton.isHidden = currentQueryText.isEmpty
        searchResults = recentConversationsProvider()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        searchField.becomeFirstResponder()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !searchField.isFirstResponder { searchField.becomeFirstResponder() }
    }

    override var keyCommands: [UIKeyCommand]? {
        (super.keyCommands ?? []) + UIKeyCommand.searchShortcuts(escape: #selector(didPressEscape), number: #selector(handleShortcutKeyCommand(_:)))
    }

    @objc private func handleShortcutKeyCommand(_ command: UIKeyCommand) {
        if let number = command.shortcutDigit { didPressCommandNumber(number) }
    }

    private func setupViews() {
        let icon = UIImageView(image: UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))).with {
            $0.tintColor = .secondaryLabel
            $0.contentMode = .scaleAspectFit
        }
        clearButton.with {
            $0.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)), for: .normal)
            $0.tintColor = .tertiaryLabel
            $0.accessibilityLabel = String(localized: "Clear")
            $0.addTarget(self, action: #selector(clearButtonTapped), for: .touchUpInside)
        }
        searchField.with {
            $0.font = .systemFont(ofSize: 16)
            $0.attributedPlaceholder = NSAttributedString(string: String(localized: "Search conversations..."), attributes: [.foregroundColor: UIColor.tertiaryLabel])
            $0.returnKeyType = .go
            $0.autocorrectionType = .no
            $0.autocapitalizationType = .none
            $0.spellCheckingType = .no
            $0.delegate = self
            $0.keyboardNavigationDelegate = self
            $0.addTarget(self, action: #selector(searchFieldTextDidChange), for: .editingChanged)
        }
        let header = UIStackView(arrangedSubviews: [icon, searchField, clearButton]).with {
            $0.alignment = .center
            $0.spacing = 10
            $0.setCustomSpacing(6, after: searchField)
            $0.isLayoutMarginsRelativeArrangement = true
            $0.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 10)
        }
        let divider = UIView().with { $0.backgroundColor = .separator }
        tableView.with {
            $0.keyboardDismissMode = isFloatingPanel ? .none : .interactive
            $0.delegate = self
            $0.dataSource = self
            $0.register(SearchResultCell.self, forCellReuseIdentifier: SearchResultCell.reuseIdentifier)
            $0.backgroundColor = .clear
            $0.separatorStyle = .none
            $0.rowHeight = UITableView.automaticDimension
            $0.estimatedRowHeight = 54
            $0.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 6))
            $0.tableFooterView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 6))
            $0.contentInsetAdjustmentBehavior = .never
        }
        statusView.isUserInteractionEnabled = false
        statusTitleLabel.with {
            $0.font = .systemFont(ofSize: 14, weight: .medium)
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
        }
        statusSubtitleLabel.with {
            $0.font = .systemFont(ofSize: 12.5)
            $0.textColor = .tertiaryLabel
            $0.textAlignment = .center
            $0.numberOfLines = 2
        }
        let statusStack = UIStackView(arrangedSubviews: [statusTitleLabel, statusSubtitleLabel]).with {
            $0.axis = .vertical
            $0.spacing = 4
            $0.alignment = .center
        }
        statusView.addSubview(statusStack)
        [header, divider, tableView, statusView].forEach(view.addSubview)

        icon.snp.makeConstraints { $0.size.equalTo(20) }
        clearButton.snp.makeConstraints { $0.size.equalTo(32) }
        searchField.snp.makeConstraints { $0.height.equalTo(header) }
        header.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(isFloatingPanel ? 0 : 8)
            make.horizontalEdges.equalToSuperview()
            make.height.equalTo(52)
        }
        divider.snp.makeConstraints { make in
            make.top.equalTo(header.snp.bottom)
            make.horizontalEdges.equalToSuperview()
            make.height.equalTo(0.5)
        }
        tableView.snp.makeConstraints { make in
            make.top.equalTo(divider.snp.bottom)
            make.horizontalEdges.equalToSuperview()
            if isFloatingPanel { make.bottom.equalToSuperview() } else { make.bottom.equalTo(view.keyboardLayoutGuide.snp.top) }
        }
        statusView.snp.makeConstraints { $0.edges.equalTo(tableView) }
        statusStack.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.left.greaterThanOrEqualToSuperview().offset(24)
            make.right.lessThanOrEqualToSuperview().offset(-24)
            make.width.lessThanOrEqualTo(320)
        }
    }

    @objc func performSearch(query: String) {
        let token = UUID()
        currentSearchToken = token
        let provider = searchConversationsProvider
        searchQueue.async { [weak self] in
            let results = provider(query)
            Task { @MainActor [weak self] in
                guard let self, currentSearchToken == token else { return }
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self, currentSearchToken == token else { return }
                    searchResults = results
                }
            }
        }
    }

    func applyQueryImmediately(_ query: String) {
        searchField.text = query
        clearButton.isHidden = currentQueryText.isEmpty
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(performSearch(query:)), object: nil)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResults = trimmed.isEmpty ? recentConversationsProvider() : searchConversationsProvider(trimmed)
    }

    @objc func searchFieldTextDidChange() {
        clearButton.isHidden = currentQueryText.isEmpty
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(performSearch(query:)), object: nil)
        let trimmed = trimmedQueryText
        if trimmed.isEmpty { searchResults = recentConversationsProvider() } else { perform(#selector(performSearch(query:)), with: trimmed, afterDelay: 0.06) }
    }

    @objc func clearButtonTapped() {
        applyQueryImmediately("")
        searchField.becomeFirstResponder()
    }

    func textFieldShouldReturn(_: UITextField) -> Bool {
        if !searchResults.isEmpty { selectRow(focusedIndexPath?.row ?? 0) }
        return false
    }

    private func updateStatusView() {
        let empty = searchResults.isEmpty
        tableView.isHidden = empty
        statusView.isHidden = !empty
        guard empty else { return }
        let hasQuery = !trimmedQueryText.isEmpty
        statusTitleLabel.text = hasQuery ? String(localized: "No Results") : String(localized: "No conversations found.")
        statusSubtitleLabel.text = hasQuery ? String(localized: "Check the spelling or try a new search.") : nil
        statusSubtitleLabel.isHidden = !hasQuery
    }

    func didPressUpArrow() { moveHighlight(by: -1) }
    func didPressDownArrow() { moveHighlight(by: 1) }
    @objc func didPressEscape() { dismissPanel(selecting: nil) }
    func didPressCommandNumber(_ number: Int) { selectRow(number - 1) }

    private func moveHighlight(by delta: Int) {
        guard !searchResults.isEmpty else { return }
        let row = focusedIndexPath.map { min(max($0.row + delta, 0), searchResults.count - 1) } ?? (delta < 0 ? searchResults.count - 1 : 0)
        updateHighlightedIndex(IndexPath(row: row, section: 0), scrollToVisible: true)
    }

    private func updateHighlightedIndex(_ newIndex: IndexPath, scrollToVisible: Bool) {
        guard searchResults.indices.contains(newIndex.row) else { return }
        let changed = focusedIndexPath != newIndex
        focusedIndexPath = newIndex
        if changed {
            tableView.visibleCells.compactMap { $0 as? SearchResultCell }.forEach {
                $0.updateHighlightState(tableView.indexPath(for: $0) == newIndex)
            }
        }
        if scrollToVisible { tableView.scrollToRow(at: newIndex, at: .none, animated: false) }
    }

    private func selectRow(_ row: Int) {
        guard searchResults.indices.contains(row) else { return }
        let id = searchResults[row].conversation.id
        Logger.ui.debugFile("selectResultAndDismiss called for conversation: \(SyncLog.id(id))")
        dismissPanel(selecting: id)
    }

    func dismissPanel(selecting conversationId: Conversation.ID?) {
        notifyCallbackIfNeeded(conversationId)
        let presenter = parent ?? self
        if presenter.presentingViewController != nil { presenter.dismiss(animated: !isFloatingPanel) }
    }

    func notifyDismissedWithoutSelectionIfNeeded() { notifyCallbackIfNeeded(nil) }

    private func notifyCallbackIfNeeded(_ conversationId: Conversation.ID?) {
        guard !hasDeliveredCallback else { return }
        hasDeliveredCallback = true
        callback(conversationId)
    }

    func scheduleRefreshAfterMenuMutation() {
        guard !hasPendingMenuRefresh else { return }
        hasPendingMenuRefresh = true
        menuHost.afterContextMenuCloses { [weak self] in
            guard let self else { return }
            hasPendingMenuRefresh = false
            let trimmed = trimmedQueryText
            if trimmed.isEmpty {
                searchResults = recentConversationsProvider()
            } else {
                NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(performSearch(query:)), object: nil)
                performSearch(query: trimmed)
            }
        }
    }

    private func resolvedConversation(for result: ConversationSearchResult) -> Conversation {
        ConversationManager.shared.conversation(identifier: result.conversation.id) ?? result.conversation
    }

    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { searchResults.count }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        focusedIndexPath = indexPath
        selectRow(indexPath.row)
    }

    func tableView(_: UITableView, didUpdateFocusIn context: UITableViewFocusUpdateContext, with _: UIFocusAnimationCoordinator) {
        if let next = context.nextFocusedIndexPath { updateHighlightedIndex(next, scrollToVisible: false) }
    }

    func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard searchResults.indices.contains(indexPath.row) else { return nil }
        let conv = resolvedConversation(for: searchResults[indexPath.row])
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
            cornerRadius: 10,
            backgroundColor: .secondarySystemBackground,
            targetView: { ($0 as? SearchResultCell)?.pillView ?? $0 },
        ) { [weak self] itemID in
            guard let self, itemID.kind == "conversation",
                  let row = searchResults.firstIndex(where: { $0.conversation.id == itemID.payload })
            else { return nil }
            return IndexPath(row: row, section: 0)
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: SearchResultCell.reuseIdentifier, for: indexPath) as? SearchResultCell else {
            assertionFailure()
            return UITableViewCell()
        }
        let result = searchResults[indexPath.row]
        cell.configure(
            with: result, searchTerm: trimmedQueryText, isHighlighted: focusedIndexPath == indexPath,
            shortcutNumber: (showsShortcutBadges && indexPath.row < 9) ? (indexPath.row + 1) : nil, showsRelativeDate: !showsShortcutBadges,
        )
        cell.onHover = { [weak self, weak cell] in
            guard let self, let cell, let path = tableView.indexPath(for: cell) else { return }
            updateHighlightedIndex(path, scrollToVisible: false)
        }
        cell.accessibilityActionsProvider = { [weak self] in
            guard let self else { return [] }
            let conv = resolvedConversation(for: result)
            return menuHost.accessibilityCustomActions(
                for: .conversation(MenuConversationRef.from(conversation: conv)),
                facts: MenuFacts.forConversation(conv),
            )
        }
        return cell
    }

    class SearchResultCell: UITableViewCell {
        static let reuseIdentifier = "SearchResultCell"

        let pillView = UIView()
        let iconView = UIImageView()
        let titleLabel = UILabel()
        let subtitleLabel = UILabel()
        let trailingLabel = UILabel()
        var onHover: (() -> Void)?
        var accessibilityActionsProvider: (() -> [UIAccessibilityCustomAction])?
        private var lastHoverLocation: CGPoint?
        private static let highlightFillColor = UIColor { UIColor.label.withAlphaComponent($0.userInterfaceStyle == .dark ? 0.11 : 0.075) }

        override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
            get { accessibilityActionsProvider?() }
            set { super.accessibilityCustomActions = newValue }
        }

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            backgroundColor = .clear
            selectionStyle = .none
            pillView.with {
                $0.layer.cornerRadius = 10
                $0.layer.cornerCurve = .continuous
                $0.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:))))
            }
            iconView.with {
                $0.contentMode = .scaleAspectFit
                $0.layer.cornerRadius = 6
                $0.layer.cornerCurve = .continuous
                $0.clipsToBounds = true
            }
            let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).with {
                $0.axis = .vertical
                $0.spacing = 2
            }
            for view in [titleLabel, subtitleLabel, textStack] as [UIView] {
                view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            }
            trailingLabel.with {
                $0.textColor = .tertiaryLabel
                $0.textAlignment = .right
                $0.setContentHuggingPriority(.required, for: .horizontal)
                $0.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            let rowStack = UIStackView(arrangedSubviews: [iconView, textStack, trailingLabel]).with {
                $0.spacing = 11
                $0.alignment = .center
            }
            contentView.addSubview(pillView)
            pillView.addSubview(rowStack)
            pillView.snp.makeConstraints { make in
                make.edges.equalToSuperview().inset(UIEdgeInsets(top: 2, left: 8, bottom: 2, right: 8))
                make.height.greaterThanOrEqualTo(50)
            }
            iconView.snp.makeConstraints { $0.width.height.equalTo(28) }
            rowStack.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)) }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func prepareForReuse() {
            super.prepareForReuse()
            pillView.backgroundColor = .clear
            onHover = nil
            accessibilityActionsProvider = nil
            lastHoverLocation = nil
        }

        func configure(with result: ConversationSearchResult, searchTerm: String, isHighlighted: Bool = false, shortcutNumber: Int? = nil, showsRelativeDate: Bool = false) {
            iconView.image = result.conversation.interfaceImage
            applyText(result.conversation.title, to: titleLabel, font: .systemFont(ofSize: 14.5, weight: .semibold), color: .label, highlight: result.matchType == .title ? searchTerm : nil)

            let preview = result.messagePreview.flatMap { ConversationManager.collapsedSingleLinePreview(from: $0) }
            subtitleLabel.isHidden = preview == nil
            if let preview {
                applyText(preview, to: subtitleLabel, font: .systemFont(ofSize: 12.5), color: .secondaryLabel, highlight: result.matchType == .message ? searchTerm : nil, highlightFont: .systemFont(ofSize: 12.5, weight: .medium))
            } else { subtitleLabel.text = nil }
            if let n = shortcutNumber, (1 ... 9).contains(n) {
                trailingLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
                trailingLabel.text = "⌘\(n)"
            } else {
                trailingLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                trailingLabel.text = showsRelativeDate ? Self.formatDate(result.conversation.creation) : nil
            }
            trailingLabel.isHidden = trailingLabel.text == nil
            updateHighlightState(isHighlighted, animated: false)
        }

        func updateHighlightState(_ isHighlighted: Bool, animated: Bool = true) {
            let target = isHighlighted ? Self.highlightFillColor : .clear
            guard pillView.backgroundColor != target else { return }
            guard animated else {
                pillView.backgroundColor = target
                return
            }
            UIView.animate(withDuration: 0.08, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) { self.pillView.backgroundColor = target }
        }

        private func applyText(_ text: String, to label: UILabel, font: UIFont, color: UIColor, highlight: String?, highlightFont: UIFont? = nil) {
            if let highlight, !highlight.isEmpty {
                var attrs: [NSAttributedString.Key: Any] = [.backgroundColor: UIColor.accent.withAlphaComponent(0.20), .foregroundColor: UIColor.label]
                if let highlightFont { attrs[.font] = highlightFont }
                label.attributedText = NSAttributedString.highlightedString(text: text, searchTerm: highlight, baseAttributes: [.font: font, .foregroundColor: color], highlightAttributes: attrs)
            } else {
                label.font = font
                label.textColor = color
                label.text = text
            }
        }

        @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
            let loc = gesture.location(in: pillView)
            guard gesture.state == .began || (gesture.state == .changed && lastHoverLocation != loc) else {
                if gesture.state != .changed { lastHoverLocation = nil }
                return
            }
            lastHoverLocation = loc
            onHover?()
        }

        private static func formatDate(_ date: Date) -> String {
            let cal = Calendar.current
            if cal.isDateInYesterday(date) { return String(localized: "Yesterday") }
            let days = cal.dateComponents([.day], from: date, to: Date()).day ?? -1
            let template = cal.isDateInToday(date) ? "jm" : ((0 ..< 7).contains(days) ? "EEE" : "Md")
            let formatter = DateFormatter().with { $0.dateFormat = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: .current) }
            return formatter.string(from: date)
        }
    }
}
