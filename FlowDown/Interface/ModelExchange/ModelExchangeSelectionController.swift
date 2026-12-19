import AlertController
import Combine
import FlowDownModelExchange
import SnapKit
import Storage
import UIKit

extension ModelExchangeCapability {
    var displayName: String {
        switch self {
        case .audio: String(localized: "Audio")
        case .visual: String(localized: "Visual")
        case .tool: String(localized: "Tool")
        case .developerRole: String(localized: "Role")
        }
    }

    var modelCapability: ModelCapabilities {
        switch self {
        case .audio: .auditory
        case .visual: .visual
        case .tool: .tool
        case .developerRole: .developerRole
        }
    }

    static func summary(from capabilities: [ModelExchangeCapability]) -> String {
        let names = capabilities.map(\.displayName)
        return names.isEmpty ? String(localized: "None") : names.joined(separator: ", ")
    }
}

final class ModelExchangeSelectionController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onCancel: () -> Void = {}
    var onConfirm: ([CloudModel]) -> Void = { _ in }

    private let appName: String
    private let capabilities: [ModelExchangeCapability]
    private let multipleSelection: Bool
    private var cancellables: Set<AnyCancellable> = []
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var hasCompleted = false
    private var didShowNoModelsPrompt = false
    private var models: [CloudModel] = []
    private var selectedIds: Set<String> = []
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)

    static func makePresentedController(
        appName: String, reason _: String, capabilities: [ModelExchangeCapability], multipleSelection: Bool,
        onCancel: @escaping () -> Void, onConfirm: @escaping ([CloudModel]) -> Void,
    ) -> UIViewController {
        let size = CGSize(width: 500, height: 600)
        let controller = ModelExchangeSelectionController(appName: appName, capabilities: capabilities, multipleSelection: multipleSelection).with {
            $0.onCancel = onCancel
            $0.onConfirm = onConfirm
            $0.preferredContentSize = size
        }
        let nav = FadeBarNavigationController(rootViewController: controller).with {
            $0.navigationBar.prefersLargeTitles = false
            $0.view.backgroundColor = .systemGroupedBackground
            $0.view.tintColor = .accent
            $0.navigationBar.tintColor = .accent
            $0.modalTransitionStyle = .coverVertical
            $0.modalPresentationStyle = .formSheet
            $0.preferredContentSize = size
            $0.isModalInPresentation = true
        }
        #if targetEnvironment(macCatalyst)
            return AlertBaseController(rootViewController: nav, preferredWidth: size.width, preferredHeight: size.height)
        #else
            return nav
        #endif
    }

    init(appName: String, capabilities: [ModelExchangeCapability], multipleSelection: Bool) {
        self.appName = appName
        self.capabilities = capabilities
        self.multipleSelection = multipleSelection
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Share Models")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    deinit { lifecycleObservers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        let cancelItem = UIBarButtonItem.duoItem(
            title: String(localized: "Cancel"),
            symbol: "xmark",
            priority: .high,
        )
        cancelItem.target = self
        cancelItem.action = #selector(cancelTapped)
        navigationItem.leftBarButtonItem = cancelItem

        let doneItem = UIBarButtonItem.duoItem(
            title: String(localized: "Done"),
            symbol: "checkmark",
            priority: .high,
        )
        doneItem.style = .done
        doneItem.target = self
        doneItem.action = #selector(confirmTapped)
        navigationItem.rightBarButtonItem = doneItem

        let icon = UIImageView(image: UIImage(systemName: "square.and.arrow.up.badge.clock")).with {
            $0.preferredSymbolConfiguration = .init(pointSize: 32, weight: .regular)
            $0.tintColor = .accent
            $0.contentMode = .scaleAspectFit
        }
        let header = UIView().with { $0.addSubview(icon) }
        icon.snp.makeConstraints { make in
            make.top.bottom.equalToSuperview().inset(32)
            make.centerX.equalToSuperview()
            make.size.equalTo(32)
        }
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        tableView.with {
            $0.delegate = self
            $0.dataSource = self
            $0.allowsMultipleSelection = multipleSelection
            $0.backgroundColor = .systemGroupedBackground
            $0.estimatedSectionFooterHeight = 1
            $0.tableHeaderView = header
        }
        lifecycleObservers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleAppInactive() }
            }
        }
        ModelManager.shared.cloudModels
            .removeDuplicates()
            .ensureMainThread()
            .sink { [weak self] list in
                guard let self else { return }
                models = list
                tableView.reloadData()
                handleEmptyModelsIfNeeded()
            }
            .store(in: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.handleEmptyModelsIfNeeded() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let header = tableView.tableHeaderView else { return }
        let height = header.systemLayoutSizeFitting(
            CGSize(width: tableView.bounds.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel,
        ).height
        if header.frame.size.height != height {
            header.frame.size.height = height
            tableView.tableHeaderView = header
        }
    }

    private func filteredModels() -> [CloudModel] {
        let required = Set(capabilities.map(\.modelCapability))
        return required.isEmpty ? models : models.filter { required.isSubset(of: $0.capabilities) }
    }

    @objc private func cancelTapped() {
        guard !hasCompleted else { return }
        hasCompleted = true
        dismiss(animated: true) { [onCancel] in onCancel() }
    }

    @objc private func confirmTapped() {
        guard !hasCompleted else { return }
        let selected = filteredModels().filter { selectedIds.contains($0.id) }
        guard !selected.isEmpty else {
            presentAlert(title: "Select a model", message: "Pick at least one model to continue.")
            return
        }
        present(AlertViewController(title: "Confirm Sharing", message: "Models may contain credentials or secrets. Share with \(appName)?") { [weak self] context in
            context.addAction(title: "Cancel") { context.dispose {} }
            context.addAction(title: "Share", attribute: .accent) { [weak self] in
                context.dispose { [weak self] in
                    guard let self, !hasCompleted else { return }
                    hasCompleted = true
                    dismiss(animated: true) { self.onConfirm(selected) }
                }
            }
        }, animated: true)
    }

    private func presentAlert(title: String.LocalizationValue, message: String.LocalizationValue, onDismiss: @escaping @MainActor () -> Void = {}) {
        present(AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose(onDismiss) }
        }, animated: true)
    }

    private func handleEmptyModelsIfNeeded() {
        guard !hasCompleted, !didShowNoModelsPrompt, view.window != nil, filteredModels().isEmpty else { return }
        didShowNoModelsPrompt = true
        presentAlert(title: "No Models Available", message: "Add models in Settings before sharing.") { [weak self] in self?.cancelTapped() }
    }

    private func handleAppInactive() {
        guard !hasCompleted else { return }
        hasCompleted = true
        // Dismiss from the presenter so an alert shown above this sheet goes with it.
        guard let presenter = presentingViewController else {
            onCancel()
            return
        }
        presenter.dismiss(animated: true) { [onCancel] in onCancel() }
    }

    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { filteredModels().count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let model = filteredModels()[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
        var content = cell.defaultContentConfiguration()
        content.text = model.modelDisplayName
        content.secondaryText = model.tags.joined(separator: ", ")
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = selectedIds.contains(model.id) ? .checkmark : .none
        return cell
    }

    func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? {
        let caps = ModelExchangeCapability.summary(from: capabilities)
        let line1 = String(localized: "\(appName) is requesting access to your models.")
        let line2 = String(localized: "Model(s) listed here are capable of: \(caps). Your models are encrypted during this sharing session, and can only be read by \(appName). But be aware that models may contain sensitive information such as credentials or secrets.")
        return "\(line1)\n\n\(line2)"
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let model = filteredModels()[indexPath.row]
        if multipleSelection { selectedIds.formSymmetricDifference([model.id]) } else { selectedIds = [model.id] }
        tableView.reloadData()
    }
}
