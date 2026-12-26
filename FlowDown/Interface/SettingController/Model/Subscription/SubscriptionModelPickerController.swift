import Combine
import ConfigurableKit
import Storage
import UIKit

/// Searchable on-demand model picker for subscription providers with large catalogs (such as OpenRouter).
/// Uses `UITableView` cell reuse so catalogs with 400+ models scroll smoothly without persisting disabled models.
final class SubscriptionModelPickerController: UIViewController {
    enum Section: Hashable { case main }
    typealias DataSource = UITableViewDiffableDataSource<Section, String>
    typealias Snapshot = NSDiffableDataSourceSnapshot<Section, String>

    private let accountID: SubscriptionAccountInfo.ID
    let tableView = UITableView(frame: .zero, style: .plain)
    let loadingIndicator = UIActivityIndicatorView(style: .medium).with {
        $0.hidesWhenStopped = true
    }
    let noMatchLabel = UILabel().with {
        $0.text = String(localized: "No Matching Models")
        $0.font = .systemFont(ofSize: 14, weight: .medium)
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.isHidden = true
    }
    private let errorLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .subheadline)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 0
    }
    private lazy var retryButton: UIButton = {
        var config = UIButton.Configuration.tinted()
        config.title = String(localized: "Retry")
        config.cornerStyle = .medium
        let button = UIButton(configuration: config)
        button.addAction(UIAction { [weak self] _ in self?.loadCatalog(forceRefresh: true) }, for: .touchUpInside)
        return button
    }()
    private lazy var errorStack = UIStackView(arrangedSubviews: [errorLabel, retryButton]).with {
        $0.axis = .vertical
        $0.alignment = .center
        $0.spacing = 12
        $0.isHidden = true
    }

    private(set) var catalog: [ManagedModelFile.Model] = []
    private var modelsByID: [String: ManagedModelFile.Model] = [:]
    private(set) var displayedModels: [ManagedModelFile.Model] = []
    private var enabledIDs: Set<String> = []
    private var currentQuery = ""
    private var loadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    lazy var dataSource: DataSource = DataSource(tableView: tableView) { [weak self] tableView, indexPath, identifier in
        let cell = tableView.dequeueReusableCell(withIdentifier: SubscriptionCatalogModelCell.reuseIdentifier, for: indexPath) as! SubscriptionCatalogModelCell
        guard let self, let model = modelsByID[identifier] else { return cell }
        let isOn = enabledIDs.contains(model.identifier)
        cell.configure(name: model.name, detail: Self.detailText(for: model), isOn: isOn) { [weak self] newValue in
            self?.setModel(model, isOn: newValue)
        }
        return cell
    }

    init(accountID: SubscriptionAccountInfo.ID) {
        self.accountID = accountID
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Choose Models")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    static func detailText(for model: ManagedModelFile.Model) -> String {
        let capabilities = [ModelCapabilities.visual, .tool]
            .filter(model.capabilities.contains)
            .map { String(localized: $0.title) }
            .joinedWithLocalizedComma()
        return capabilities.isEmpty ? model.identifier : capabilities
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background

        tableView.with {
            $0.separatorStyle = .singleLine
            $0.separatorInset = .zero
            $0.backgroundColor = .clear
            $0.allowsSelection = false
            $0.keyboardDismissMode = .onDrag
            $0.register(SubscriptionCatalogModelCell.self, forCellReuseIdentifier: SubscriptionCatalogModelCell.reuseIdentifier)
        }
        _ = dataSource

        view.addSubviews([tableView, loadingIndicator, noMatchLabel, errorStack])
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        loadingIndicator.snp.makeConstraints { $0.center.equalTo(view.safeAreaLayoutGuide) }
        noMatchLabel.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide)
            make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            make.horizontalEdges.equalTo(view.safeAreaLayoutGuide).inset(16)
        }
        errorStack.snp.makeConstraints { make in
            make.centerY.equalTo(view.safeAreaLayoutGuide)
            make.horizontalEdges.equalTo(view.safeAreaLayoutGuide).inset(24)
        }

        attachSearchController(placeholder: "Search Models", delegate: self)
        syncEnabledIDs(from: SubscriptionAccountSource.shared.account(accountID))

        SubscriptionAccountSource.shared.accounts
            .removeDuplicates()
            .dropFirst()
            .ensureMainThread()
            .sink { [weak self] accounts in
                guard let self else { return }
                guard let account = accounts.first(where: { $0.id.lowercased() == self.accountID.lowercased() }) else {
                    if isVisible { navigationController?.popViewController(animated: true) }
                    return
                }
                syncEnabledIDs(from: account)
                syncVisibleSwitches()
            }
            .store(in: &cancellables)

        if let cached = SubscriptionAccountSource.shared.cachedOpenRouterCatalog(for: accountID) {
            applyLoadedCatalog(cached)
        } else {
            loadCatalog(forceRefresh: false)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController == nil || isMovingFromParent {
            loadTask?.cancel()
        }
    }

    func loadCatalog(forceRefresh: Bool) {
        loadTask?.cancel()
        errorStack.isHidden = true
        noMatchLabel.isHidden = true
        if catalog.isEmpty {
            loadingIndicator.startAnimating()
        }
        loadTask = Task { [weak self, accountID] in
            do {
                let loaded = try await SubscriptionAccountSource.shared.fetchOpenRouterCatalog(
                    accountID: accountID,
                    forceRefresh: forceRefresh,
                )
                guard !Task.isCancelled, let self else { return }
                loadingIndicator.stopAnimating()
                applyLoadedCatalog(loaded)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                loadingIndicator.stopAnimating()
                if catalog.isEmpty {
                    errorLabel.text = error.localizedDescription
                    errorStack.isHidden = false
                }
            }
        }
    }

    func applyFilter(_ query: String) {
        currentQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            displayedModels = catalog
        } else {
            displayedModels = catalog.filter {
                $0.name.localizedCaseInsensitiveContains(trimmed)
                    || $0.identifier.localizedCaseInsensitiveContains(trimmed)
            }
        }
        var snapshot = Snapshot()
        if !displayedModels.isEmpty {
            snapshot.appendSections([.main])
            snapshot.appendItems(displayedModels.map(\.identifier), toSection: .main)
        }
        dataSource.apply(snapshot, animatingDifferences: false)
        noMatchLabel.isHidden = catalog.isEmpty || !displayedModels.isEmpty || trimmed.isEmpty
    }

    private func applyLoadedCatalog(_ loaded: [ManagedModelFile.Model]) {
        catalog = loaded
        modelsByID = Dictionary(uniqueKeysWithValues: loaded.map { ($0.identifier, $0) })
        syncEnabledIDs(from: SubscriptionAccountSource.shared.account(accountID))
        errorStack.isHidden = true
        applyFilter(currentQuery)
    }

    private func setModel(_ model: ManagedModelFile.Model, isOn: Bool) {
        if isOn {
            enabledIDs.insert(model.identifier)
        } else {
            enabledIDs.remove(model.identifier)
        }
        SubscriptionAccountSource.shared.setOpenRouterModel(model, isOn: isOn, accountID: accountID)
    }

    private func syncEnabledIDs(from account: SubscriptionAccountInfo?) {
        let identifiers = (account?.models ?? [])
            .filter(\.isOn)
            .compactMap { SubscriptionModelID($0.id)?.modelIdentifier }
        enabledIDs = Set(identifiers)
    }

    private func syncVisibleSwitches() {
        for indexPath in tableView.indexPathsForVisibleRows ?? [] {
            guard let identifier = dataSource.itemIdentifier(for: indexPath),
                  let cell = tableView.cellForRow(at: indexPath) as? SubscriptionCatalogModelCell
            else { continue }
            cell.updateSwitch(isOn: enabledIDs.contains(identifier))
        }
    }
}

extension SubscriptionModelPickerController: UISearchBarDelegate, UISearchControllerDelegate {
    func searchBar(_: UISearchBar, textDidChange searchText: String) {
        applyFilter(searchText)
    }

    func searchBarCancelButtonClicked(_: UISearchBar) {
        applyFilter("")
    }

    func didDismissSearchController(_: UISearchController) {
        applyFilter("")
    }
}

final class SubscriptionCatalogModelCell: UITableViewCell {
    static let reuseIdentifier = "CatalogModelCell"

    let content = ConfigurableToggleActionView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        clipsToBounds = true
        content.configure(icon: .modelCloud)
        let wrapper = AutoLayoutMarginView(content)
        contentView.addSubview(wrapper)
        wrapper.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        content.actionBlock = { _ in }
    }

    func configure(name: String, detail: String, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        content.actionBlock = { _ in }
        content.configure(title: "\(name)")
        content.configure(description: "\(detail)")
        content.switchView.accessibilityLabel = name
        content.boolValue = isOn
        content.actionBlock = onToggle
    }

    func updateSwitch(isOn: Bool) {
        let currentAction = content.actionBlock
        content.actionBlock = { _ in }
        content.boolValue = isOn
        content.actionBlock = currentAction
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        preservesSuperviewLayoutMargins = false
        separatorInset = .zero
        layoutMargins = .zero
    }
}
