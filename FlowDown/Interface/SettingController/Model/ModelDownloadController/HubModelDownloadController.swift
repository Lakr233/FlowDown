import ConfigurableKit
import Foundation
import UIKit

/// Search page for downloadable MLX models. A segmented control at the top picks the
/// source (Hugging Face or ModelScope); search, details and downloads all follow it.
class HubModelDownloadController: UIViewController {
    enum Section: String { case main }
    typealias DataSource = UITableViewDiffableDataSource<Section, HubModelSummary>
    typealias Snapshot = NSDiffableDataSourceSnapshot<Section, HubModelSummary>

    let activityIndicator = UIActivityIndicatorView(style: .medium)
    private var searchTask: Task<Void, Never>?
    private var isFirstAppear = true
    let tableView = UITableView(frame: .zero, style: .plain)
    let dataSource: DataSource
    let transport: HubTransport

    private(set) var source: ModelHubSource
    lazy var sourceControl = UISegmentedControl(items: ModelHubSource.allCases.map(\.displayName)).with {
        $0.selectedSegmentIndex = ModelHubSource.allCases.firstIndex(of: source) ?? 0
        $0.accessibilityIdentifier = "hub-source-picker"
        $0.accessibilityLabel = String(localized: "Model Source")
        $0.addTarget(self, action: #selector(sourceChanged), for: .valueChanged)
    }

    private let sourceBar = UIView()

    @TypedStorage(key: "ModelDownloadController.anchorToVerifiedAuthorMLX", defaultValue: true)
    var anchorToVerifiedAuthorMLX { didSet { updateDataSource() } }

    @TypedStorage(key: "ModelDownloadController.anchorToTextGenerationModels", defaultValue: true)
    var anchorToTextGenerationModels { didSet { updateDataSource() } }

    lazy var filterBarItem = MenuHost.barButtonItem(
        title: String(localized: "Filter Options"),
        symbol: "line.3.horizontal.decrease",
        priority: .low,
    ) { [weak self] in
        self?.createFilterMenuItems() ?? []
    }

    init(source: ModelHubSource = .preferred(), transport: HubTransport = URLSessionHubTransport.shared) {
        self.source = source
        self.transport = transport
        dataSource = DataSource(tableView: tableView) { tableView, indexPath, model in
            let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath) as! ConfigurablePageCell
            cell.configure(icon: .modelLocal, title: Self.displayName(for: model), description: Self.detail(for: model))
            return cell
        }
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Download Model")
        dataSource.defaultRowAnimation = .fade
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    static func displayName(for model: HubModelSummary) -> String {
        let prefix = model.author.lowercased() + "/"
        return model.id.lowercased().hasPrefix(prefix) && !model.author.isEmpty ? String(model.id.dropFirst(prefix.count)) : model.id
    }

    static func detail(for model: HubModelSummary) -> String {
        [model.author, model.task.replacingOccurrences(of: "-", with: " ").capitalized].filter { !$0.isEmpty }.joinedWithLocalizedComma()
    }

    var searchQuery: HubSearchQuery {
        HubSearchQuery(
            keyword: navigationItem.searchController?.searchBar.text ?? "",
            verifiedAuthorOnly: anchorToVerifiedAuthorMLX,
            textGenerationOnly: anchorToTextGenerationModels,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        defer { updateDataSource() }
        view.backgroundColor = .background
        sourceBar.backgroundColor = .background
        sourceBar.addSubview(sourceControl)
        sourceControl.snp.makeConstraints { make in
            make.top.equalToSuperview().inset(8)
            make.bottom.equalToSuperview().inset(8)
            make.leading.trailing.equalToSuperview().inset(16)
        }
        view.addSubviews([tableView, sourceBar])
        sourceBar.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide)
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
        tableView.with {
            $0.separatorStyle = .singleLine
            $0.separatorInset = .zero
            $0.delegate = self
            $0.dataSource = dataSource
            $0.register(ConfigurablePageCell.self, forCellReuseIdentifier: "cell")
        }
        tableView.snp.makeConstraints { make in
            make.top.equalTo(sourceBar.snp.bottom)
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
        }
        // Only add the spinner when animating to avoid empty glass artifacts.
        updateRightBarButtons()
        activityIndicator.stopAnimating()
        attachSearchController(placeholder: "Search Model", delegate: self)
    }

    private func updateRightBarButtons() {
        if activityIndicator.isAnimating {
            let spinnerItem = UIBarButtonItem(customView: activityIndicator)
            spinnerItem.title = String(localized: "Refresh")
            spinnerItem.accessibilityLabel = String(localized: "Refresh")
            spinnerItem.applyDuoPriority(.low)
            navigationItem.rightBarButtonItems = [filterBarItem, spinnerItem]
        } else {
            navigationItem.rightBarButtonItems = [filterBarItem]
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard isFirstAppear else { return }
        isFirstAppear = false
        presentSettingAlert(
            title: "Warning",
            message: "Features provided by this page are suitable for users who have experience deploying large language models. Running models that exceed the resources of the device may cause the application or system to crash. Please proceed with caution.\n\nReady to dive in? Select a model to see its size and details.",
            cancelTitle: "Cancel",
            onCancel: { [weak self] in self?.navigationController?.popViewController(animated: true) },
        )
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController == nil || isMovingFromParent { searchTask?.cancel() }
    }

    @objc func sourceChanged() {
        let index = sourceControl.selectedSegmentIndex
        guard ModelHubSource.allCases.indices.contains(index) else { return }
        select(source: ModelHubSource.allCases[index])
    }

    func select(source newValue: ModelHubSource) {
        ModelHubSource.remember(newValue)
        guard newValue != source else { return }
        source = newValue
        sourceControl.selectedSegmentIndex = ModelHubSource.allCases.firstIndex(of: newValue) ?? 0
        dataSource.apply(Snapshot(), animatingDifferences: false)
        updateDataSource()
    }

    func updateDataSource() {
        searchTask?.cancel()
        activityIndicator.startAnimating()
        updateRightBarButtons()
        let hub = source.hub
        let query = searchQuery
        let transport = transport
        searchTask = Task { [weak self] in
            let models: [HubModelSummary]
            do { models = try await hub.search(query, transport: transport) } catch {
                if Task.isCancelled { return }
                Logger.model.errorFile("model search failed on \(hub.source.rawValue): \(error.logCode)")
                models = []
            }
            guard !Task.isCancelled, let self else { return }
            var snapshot = Snapshot()
            snapshot.appendSections([.main])
            snapshot.appendItems(models.reduce(into: [HubModelSummary]()) { if !$0.contains($1) { $0.append($1) } })
            dataSource.apply(snapshot, animatingDifferences: true, completion: nil)
            activityIndicator.stopAnimating()
            updateRightBarButtons()
        }
    }

    func createFilterMenuItems() -> [UIMenuElement] {
        [
            inlineMenu("Filter Options", [
                menuAction("Text Model Only", icon: "text.append", state: anchorToTextGenerationModels ? .on : .off) { [weak self] in self?.anchorToTextGenerationModels.toggle() },
                menuAction("Verified Model Only", icon: "rosette", state: anchorToVerifiedAuthorMLX ? .on : .off) { [weak self] in self?.anchorToVerifiedAuthorMLX.toggle() },
            ]),
        ]
    }
}

extension HubModelDownloadController: UITableViewDelegate, UISearchBarDelegate, UISearchControllerDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if let model = dataSource.itemIdentifier(for: indexPath) {
            navigationController?.pushViewController(HubModelDetailController(model: model, transport: transport), animated: true)
        }
    }

    func searchBar(_: UISearchBar, textDidChange _: String) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(commitSearch), object: nil)
        perform(#selector(commitSearch), with: nil, afterDelay: 0.25)
    }

    @objc func commitSearch() { updateDataSource() }

    /// Cancelling empties the field without `textDidChange`.
    func didDismissSearchController(_: UISearchController) { updateDataSource() }
}
