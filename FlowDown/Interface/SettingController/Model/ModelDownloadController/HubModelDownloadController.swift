import ConfigurableKit
import Foundation
import UIKit

class HubModelDownloadController: UIViewController {
    struct RemoteModel: Codable, Equatable, Hashable {
        let id: String
        let author: String
        let downloads: Int
        let pipeline_tag: String
    }

    enum Section: String { case main }
    typealias DataSource = UITableViewDiffableDataSource<Section, RemoteModel>
    typealias Snapshot = NSDiffableDataSourceSnapshot<Section, RemoteModel>

    let activityIndicator = UIActivityIndicatorView(style: .medium)
    var searchTask: URLSessionDataTask?
    var searchSession = UUID()
    private var isFirstAppear = true
    let tableView = UITableView(frame: .zero, style: .plain)
    let dataSource: DataSource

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

    init() {
        dataSource = DataSource(tableView: tableView) { tableView, indexPath, model in
            let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath) as! ConfigurablePageCell
            var name = model.id
            if name.lowercased().hasPrefix(model.author.lowercased() + "/") { name = String(name.dropFirst(model.author.count + 1)) }
            cell.configure(icon: .modelLocal, title: name, description: [model.author, model.pipeline_tag.capitalized].filter { !$0.isEmpty }.joined(separator: ", "))
            return cell
        }
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Download Model")
        dataSource.defaultRowAnimation = .fade
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        defer { updateDataSource() }
        view.backgroundColor = .background
        view.addSubview(tableView)
        tableView.with {
            $0.separatorStyle = .singleLine
            $0.separatorInset = .zero
            $0.delegate = self
            $0.dataSource = dataSource
            $0.register(ConfigurablePageCell.self, forCellReuseIdentifier: "cell")
        }
        tableView.snp.makeConstraints { make in
            make.top.equalToSuperview()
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

    func updateDataSource() {
        let searchKey = navigationItem.searchController?.searchBar.text ?? ""
        activityIndicator.startAnimating()
        updateRightBarButtons()
        let session = UUID()
        searchSession = session
        fetchModel(keyword: searchKey) { [weak self] models in
            guard let self, searchSession == session else { return }
            var snapshot = Snapshot()
            snapshot.appendSections([.main])
            snapshot.appendItems(models)
            dataSource.apply(snapshot, animatingDifferences: true)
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

    func fetchModel(keyword: String, completion: @escaping ([RemoteModel]) -> Void) {
        searchTask?.cancel()
        searchTask = nil
        var components = URLComponents(string: "https://huggingface.co/api/models")!
        components.queryItems = [
            URLQueryItem(name: "full", value: "full"),
            anchorToVerifiedAuthorMLX ? URLQueryItem(name: "author", value: "mlx-community") : nil,
            anchorToTextGenerationModels ? URLQueryItem(name: "filter", value: "text-generation") : nil,
            URLQueryItem(name: "sort", value: "downloads"),
            keyword.isEmpty ? nil : URLQueryItem(name: "search", value: keyword),
        ].compactMap(\.self)
        guard let url = components.url else { return completion([]) }

        var task: URLSessionDataTask?
        task = URLSession.shared.dataTask(with: URLRequest(url: url)) { [weak self] data, _, _ in
            let array = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [[String: Any]]
            let models = array?.compactMap(RemoteModel.init(dic:)) ?? []
            Task { @MainActor [weak self] in
                guard let self else { return }
                if searchTask === task { searchTask = nil }
                completion(models)
            }
        }
        searchTask = task
        task?.resume()
    }
}

extension HubModelDownloadController: UITableViewDelegate, UISearchBarDelegate, UISearchControllerDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if let model = dataSource.itemIdentifier(for: indexPath) { navigationController?.pushViewController(HubModelDetailController(model: model), animated: true) }
    }

    func searchBar(_: UISearchBar, textDidChange _: String) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(commitSearch), object: nil)
        perform(#selector(commitSearch), with: nil, afterDelay: 0.25)
    }

    @objc func commitSearch() { updateDataSource() }
}

private extension HubModelDownloadController.RemoteModel {
    init?(dic: [String: Any]) {
        guard let id = dic["id"] as? String, !id.isEmpty else { return nil }
        self.init(id: id, author: dic["author"] as? String ?? "", downloads: dic["downloads"] as? Int ?? 0, pipeline_tag: dic["pipeline_tag"] as? String ?? "")
    }
}
