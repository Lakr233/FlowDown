//
//  SearchContentController.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import GameController
import SnapKit
import Storage
import UIKit

class SearchContentController: UIViewController {
    static let searchRowHeight: CGFloat = 52
    static let dividerHeight: CGFloat = 0.5
    static let tableVerticalPadding: CGFloat = 6
    static let estimatedRowHeight: CGFloat = 54
    static let compactStatusHeight: CGFloat = 96
    static let maxFloatingPanelHeight: CGFloat = 472

    private var callback: ConversationSearchController.SearchCallback
    private var hasDeliveredCallback = false

    let isFloatingPanel: Bool
    var onPreferredHeightChange: ((CGFloat) -> Void)?

    private let recentConversationsProvider: () -> [ConversationSearchResult]
    private let searchConversationsProvider: (String) -> [ConversationSearchResult]

    let searchHeaderView = UIView()
    let searchIconView = UIImageView()
    let searchField = SpotlightSearchField()
    let clearButton = UIButton(type: .system)
    let dividerView = UIView()

    let tableView = UITableView(frame: .zero, style: .plain)
    let statusView = UIView()
    let statusTitleLabel = UILabel()
    let statusSubtitleLabel = UILabel()

    private var currentSearchToken = UUID()
    private var keyboardObserverTokens: [NSObjectProtocol] = []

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
        didSet {
            Logger.ui.debugFile("highlightedIndex updated: \(String(describing: focusedIndexPath))")
        }
    }

    var currentQueryText: String {
        searchField.text ?? ""
    }

    var trimmedQueryText: String {
        currentQueryText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var showsShortcutBadges: Bool {
        #if targetEnvironment(macCatalyst)
            true
        #else
            isFloatingPanel || (UIDevice.current.userInterfaceIdiom != .phone && GCKeyboard.coalesced != nil)
        #endif
    }

    var preferredPanelHeight: CGFloat {
        let headerHeight = Self.searchRowHeight + Self.dividerHeight
        if searchResults.isEmpty {
            return headerHeight + Self.compactStatusHeight
        }
        let rowsHeight = Self.tableVerticalPadding * 2
            + CGFloat(searchResults.count) * Self.estimatedRowHeight
        return min(Self.maxFloatingPanelHeight, headerHeight + rowsHeight)
    }

    init(
        callback: @escaping ConversationSearchController.SearchCallback,
        isFloatingPanel: Bool = false,
        recentConversationsProvider: @escaping () -> [ConversationSearchResult] = {
            ConversationManager.shared.recentConversations()
        },
        searchConversationsProvider: @escaping (String) -> [ConversationSearchResult] = { query in
            ConversationManager.shared.searchConversations(query: query)
        },
    ) {
        self.callback = callback
        self.isFloatingPanel = isFloatingPanel
        self.recentConversationsProvider = recentConversationsProvider
        self.searchConversationsProvider = searchConversationsProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for token in keyboardObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = isFloatingPanel ? .clear : .background

        setupSearchHeader()
        setupTableView()
        setupStatusView()
        observeHardwareKeyboardChanges()

        updateClearButtonVisibility()
        loadRecentConversations()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        searchField.becomeFirstResponder()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !searchField.isFirstResponder {
            searchField.becomeFirstResponder()
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []

        let escape = UIKeyCommand(
            input: UIKeyCommand.inputEscape,
            modifierFlags: [],
            action: #selector(handleEscapeKeyCommand),
        )
        escape.wantsPriorityOverSystemBehavior = true
        commands.append(escape)

        for number in 1 ... 9 {
            let shortcut = UIKeyCommand(
                input: String(number),
                modifierFlags: [.command],
                action: #selector(handleShortcutKeyCommand(_:)),
            )
            shortcut.wantsPriorityOverSystemBehavior = true
            commands.append(shortcut)
        }

        return commands
    }

    @objc private func handleEscapeKeyCommand() {
        didPressEscape()
    }

    @objc private func handleShortcutKeyCommand(_ command: UIKeyCommand) {
        guard let input = command.input, let number = Int(input), (1 ... 9).contains(number) else {
            return
        }
        didPressCommandNumber(number)
    }

    private func setupSearchHeader() {
        searchHeaderView.backgroundColor = .clear
        view.addSubview(searchHeaderView)

        let topOffset: CGFloat = isFloatingPanel ? 0 : 8
        searchHeaderView.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide.snp.top).offset(topOffset)
            make.left.right.equalToSuperview()
            make.height.equalTo(Self.searchRowHeight)
        }

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        searchIconView.image = UIImage(systemName: "magnifyingglass", withConfiguration: iconConfig)
        searchIconView.tintColor = .secondaryLabel
        searchIconView.contentMode = .scaleAspectFit
        searchHeaderView.addSubview(searchIconView)
        searchIconView.snp.makeConstraints { make in
            make.left.equalToSuperview().offset(16)
            make.centerY.equalToSuperview()
            make.width.height.equalTo(20)
        }

        let clearConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        clearButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: clearConfig), for: .normal)
        clearButton.tintColor = .tertiaryLabel
        clearButton.addTarget(self, action: #selector(clearButtonTapped), for: .touchUpInside)
        clearButton.isHidden = true
        searchHeaderView.addSubview(clearButton)
        clearButton.snp.makeConstraints { make in
            make.right.equalToSuperview().offset(-10)
            make.centerY.equalToSuperview()
            make.width.height.equalTo(32)
        }

        searchField.borderStyle = .none
        searchField.backgroundColor = .clear
        searchField.font = .systemFont(ofSize: 16, weight: .regular)
        searchField.textColor = .label
        searchField.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Search conversations..."),
            attributes: [.foregroundColor: UIColor.tertiaryLabel],
        )
        searchField.returnKeyType = .go
        searchField.autocorrectionType = .no
        searchField.autocapitalizationType = .none
        searchField.spellCheckingType = .no
        searchField.clearButtonMode = .never
        searchField.delegate = self
        searchField.keyboardNavigationDelegate = self
        searchField.addTarget(self, action: #selector(searchFieldTextDidChange), for: .editingChanged)
        searchHeaderView.addSubview(searchField)
        searchField.snp.makeConstraints { make in
            make.left.equalTo(searchIconView.snp.right).offset(10)
            make.right.equalTo(clearButton.snp.left).offset(-6)
            make.top.bottom.equalToSuperview()
        }

        dividerView.backgroundColor = .separator
        view.addSubview(dividerView)
        dividerView.snp.makeConstraints { make in
            make.top.equalTo(searchHeaderView.snp.bottom)
            make.left.right.equalToSuperview()
            make.height.equalTo(Self.dividerHeight)
        }
    }

    private func setupTableView() {
        tableView.keyboardDismissMode = isFloatingPanel ? .none : .interactive
        tableView.delegate = self
        tableView.dataSource = self
        tableView.register(SearchResultCell.self, forCellReuseIdentifier: SearchResultCell.reuseIdentifier)
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.showsHorizontalScrollIndicator = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = Self.estimatedRowHeight
        tableView.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: Self.tableVerticalPadding))
        tableView.tableFooterView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: Self.tableVerticalPadding))
        tableView.contentInsetAdjustmentBehavior = .never

        view.addSubview(tableView)
        tableView.snp.makeConstraints { make in
            make.top.equalTo(dividerView.snp.bottom)
            make.left.right.equalToSuperview()
            if isFloatingPanel {
                make.bottom.equalToSuperview()
            } else {
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
        }
    }

    private func observeHardwareKeyboardChanges() {
        let reloadVisible: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tableView.reloadData()
            }
        }
        keyboardObserverTokens.append(
            NotificationCenter.default.addObserver(
                forName: .GCKeyboardDidConnect,
                object: nil,
                queue: .main,
                using: reloadVisible,
            ),
        )
        keyboardObserverTokens.append(
            NotificationCenter.default.addObserver(
                forName: .GCKeyboardDidDisconnect,
                object: nil,
                queue: .main,
                using: reloadVisible,
            ),
        )
    }

    private let searchQueue = DispatchQueue(
        label: "SearchContentController.searchQueue",
        qos: .userInitiated,
    )

    func loadRecentConversations() {
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(performSearch(query:)),
            object: nil,
        )
        searchResults = recentConversationsProvider()
    }

    @objc func performSearch(query: String) {
        let token = UUID()
        currentSearchToken = token
        let provider = searchConversationsProvider
        searchQueue.async { [weak self] in
            let results = provider(query)
            Task { @MainActor [weak self] in
                guard let self, self.currentSearchToken == token else { return }
                self.searchResults = results
            }
        }
    }

    /// Synchronously applies a query string (used for immediate search updates
    /// and deterministic verification/testing).
    func applyQueryImmediately(_ query: String) {
        searchField.text = query
        updateClearButtonVisibility()
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(performSearch(query:)),
            object: nil,
        )
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchResults = recentConversationsProvider()
        } else {
            searchResults = searchConversationsProvider(trimmed)
        }
    }

    func handleEnterKey() {
        guard !searchResults.isEmpty else { return }
        let targetIndexPath = focusedIndexPath ?? IndexPath(row: 0, section: 0)
        selectResultAndDismiss(at: targetIndexPath)
    }

    func updateHighlightedIndex(_ newIndex: IndexPath, scrollToVisible: Bool = true) {
        guard newIndex.row >= 0, newIndex.row < searchResults.count else { return }
        let previousIndex = focusedIndexPath
        focusedIndexPath = newIndex

        if previousIndex != newIndex {
            let cells = tableView.visibleCells.compactMap { $0 as? SearchResultCell }
            for visibleCell in cells {
                let shouldHighlight = tableView.indexPath(for: visibleCell) == newIndex
                visibleCell.updateHighlightState(shouldHighlight)
            }
        }

        if scrollToVisible {
            tableView.scrollToRow(at: newIndex, at: .none, animated: false)
        }
    }

    func selectResultAndDismiss(at indexPath: IndexPath) {
        guard indexPath.row >= 0, indexPath.row < searchResults.count else { return }

        let result = searchResults[indexPath.row]
        let conversationId = result.conversation.id
        Logger.ui.debugFile("selectResultAndDismiss called for conversation: \(conversationId)")
        dismissPanel(selecting: conversationId)
    }

    func dismissPanel(selecting conversationId: Conversation.ID?) {
        let presenter = parent ?? self
        deliverResult(conversationId)
        if presenter.presentingViewController != nil {
            presenter.dismiss(animated: !isFloatingPanel)
        }
    }

    func notifyDismissedWithoutSelectionIfNeeded() {
        deliverResult(nil)
    }

    private func deliverResult(_ conversationId: Conversation.ID?) {
        guard !hasDeliveredCallback else { return }
        hasDeliveredCallback = true
        callback(conversationId)
    }
}
