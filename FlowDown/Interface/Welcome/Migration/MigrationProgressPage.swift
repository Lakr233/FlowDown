import Combine
import SnapKit
import Storage
import UIKit

final class MigrationProgressPage: UIViewController, UITableViewDelegate {
    nonisolated enum Section: Hashable { case steps }

    private let flow: MigrationFlow
    private let isReimport: Bool
    private var latestIsReimportMode = false
    private var cancellables: Set<AnyCancellable> = []
    private var currentViewState: MigrationProgressViewState

    let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let headerContainer = UIView()
    let titleLabel = UILabel().with {
        $0.font = WelcomeFlow.titleFont
        $0.textColor = .label
        $0.textAlignment = .center
        $0.numberOfLines = 0
        $0.adjustsFontSizeToFitWidth = true
        $0.minimumScaleFactor = 0.75
        $0.accessibilityTraits = .header
    }
    let subtitleLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 0
    }
    let progressView = UIProgressView(progressViewStyle: .default).with {
        $0.tintColor = .accent
        $0.trackTintColor = .tertiarySystemFill
        $0.layer.cornerRadius = 3
        $0.clipsToBounds = true
    }
    let countLabel = UILabel().with {
        let baseSize = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        $0.font = .monospacedDigitSystemFont(ofSize: baseSize, weight: .regular)
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 1
    }
    let headerSpinner = UIActivityIndicatorView(style: .medium).with {
        $0.hidesWhenStopped = true
        $0.color = .secondaryLabel
    }
    private let progressStack = UIStackView().with {
        $0.axis = .vertical
        $0.alignment = .fill
        $0.spacing = 8
    }

    private(set) lazy var actionBar = WelcomeActionBar(
        title: String(localized: "Updating…"),
        isPrimaryEnabled: false,
        action: {},
    )

    private lazy var dataSource = UITableViewDiffableDataSource<Section, MigrationStepKind>(tableView: tableView) { [weak self] tv, indexPath, kind in
        let cell = tv.dequeueReusableCell(withIdentifier: "step", for: indexPath)
        self?.configure(cell, for: kind)
        return cell
    }

    #if DEBUG
        private let previewSnapshot: MigrationFlowSnapshot?

        init(flow: MigrationFlow, isReimport: Bool = false, previewSnapshot: MigrationFlowSnapshot? = nil) {
            self.flow = flow
            self.isReimport = isReimport
            self.previewSnapshot = previewSnapshot
            let initial = previewSnapshot ?? DataAreaMigrationCoordinator.shared.uiSnapshot.value
            currentViewState = MigrationProgressViewState.make(from: initial)
            super.init(nibName: nil, bundle: nil)
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.hidesBackButton = true
        }
    #else
        init(flow: MigrationFlow, isReimport: Bool = false) {
            self.flow = flow
            self.isReimport = isReimport
            let initial = DataAreaMigrationCoordinator.shared.uiSnapshot.value
            currentViewState = MigrationProgressViewState.make(from: initial)
            super.init(nibName: nil, bundle: nil)
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.hidesBackButton = true
        }
    #endif

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(flow:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        buildHeaderView()

        tableView.with {
            $0.backgroundColor = WelcomeFlow.groupedBackground
            $0.delegate = self
            $0.register(UITableViewCell.self, forCellReuseIdentifier: "step")
            $0.dataSource = dataSource
            $0.tableHeaderView = headerContainer
            $0.allowsSelection = false
        }

        [tableView, actionBar].forEach(view.addSubview)
        tableView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }

        #if DEBUG
            if let previewSnapshot {
                apply(snapshot: previewSnapshot, animated: false)
                return
            }
        #endif

        apply(snapshot: DataAreaMigrationCoordinator.shared.uiSnapshot.value, animated: false)
        DataAreaMigrationCoordinator.shared.uiSnapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.apply(snapshot: snapshot, animated: true)
            }
            .store(in: &cancellables)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        navigationController?.view.tintColor = .accent
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTableHeaderIfNeeded()
    }

    func apply(snapshot: MigrationFlowSnapshot, animated: Bool = false) {
        latestIsReimportMode = snapshot.isReimportMode
        let nextState = MigrationProgressViewState.make(from: snapshot)
        currentViewState = nextState

        titleLabel.text = nextState.title
        subtitleLabel.text = nextState.subtitle

        switch nextState.indicator {
        case .hidden:
            progressView.isHidden = true
            countLabel.isHidden = true
            headerSpinner.stopAnimating()
            headerSpinner.isHidden = true
            progressStack.isHidden = true
        case .indeterminate:
            progressView.isHidden = true
            countLabel.isHidden = true
            headerSpinner.isHidden = false
            headerSpinner.startAnimating()
            progressStack.isHidden = false
        case let .determinate(fraction, countText):
            headerSpinner.stopAnimating()
            headerSpinner.isHidden = true
            progressView.isHidden = false
            let shouldAnimateProgress = animated && !UIAccessibility.isReduceMotionEnabled
            progressView.setProgress(Float(fraction), animated: shouldAnimateProgress)
            if let countText, !countText.isEmpty {
                countLabel.text = countText
                countLabel.isHidden = false
            } else {
                countLabel.text = nil
                countLabel.isHidden = true
            }
            progressStack.isHidden = false
        }

        let kinds = nextState.steps.map(\.kind)
        var tableSnapshot = NSDiffableDataSourceSnapshot<Section, MigrationStepKind>()
        tableSnapshot.appendSections([.steps])
        tableSnapshot.appendItems(kinds, toSection: .steps)
        tableSnapshot.reconfigureItems(kinds)
        dataSource.apply(tableSnapshot, animatingDifferences: false)

        let bar = nextState.actionBar
        actionBar.update(
            title: bar.primaryTitle,
            isPrimaryEnabled: bar.isPrimaryEnabled,
            secondaryTitle: bar.secondaryTitle,
            action: { [weak self] in self?.handleAction(bar.primaryAction) },
            secondaryAction: { [weak self] in self?.handleAction(bar.secondaryAction) },
        )

        layoutTableHeaderIfNeeded()
    }

    private func handleAction(_ action: MigrationBarAction) {
        switch action {
        case .none:
            break
        case .continueInBackground, .dismissLater:
            flow.dismiss()
        case .getStarted:
            flow.finish()
        case .retryFailedItems:
            flow.performRetryFailedItems()
        case .tryAgain:
            flow.performTryAgain(isReimport: isReimport || latestIsReimportMode)
        }
    }

    private func buildHeaderView() {
        progressView.snp.makeConstraints { $0.height.equalTo(6) }
        [progressView, countLabel, headerSpinner].forEach(progressStack.addArrangedSubview)

        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel, progressStack]).with {
            $0.axis = .vertical
            $0.alignment = .fill
            $0.spacing = 12
            $0.setCustomSpacing(20, after: subtitleLabel)
        }
        headerContainer.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.top.equalToSuperview().inset(18)
            make.leading.trailing.equalToSuperview().inset(28)
            make.bottom.equalToSuperview().inset(14)
        }
    }

    private func layoutTableHeaderIfNeeded() {
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = headerContainer.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        )
        let newFrame = CGRect(x: 0, y: 0, width: width, height: ceil(fitted.height))
        if headerContainer.frame != newFrame {
            headerContainer.frame = newFrame
            tableView.tableHeaderView = headerContainer
        }
    }

    private func configure(_ cell: UITableViewCell, for kind: MigrationStepKind) {
        let item = currentViewState.steps.first { $0.kind == kind }
        var content = cell.defaultContentConfiguration()
        content.text = item?.title ?? kind.localizedTitle
        content.textProperties.color = .label
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.accessoryType = .none
        cell.tintColor = .accent

        switch item?.status ?? .pending {
        case .pending:
            cell.accessoryView = nil
        case let .running(detail):
            cell.accessoryView = makeRunningAccessory(detail: detail)
        case .completed:
            let check = UIImageView(
                image: UIImage(systemName: "checkmark")?.applyingSymbolConfiguration(.init(pointSize: 15, weight: .semibold)),
            ).with {
                $0.tintColor = .accent
                $0.contentMode = .scaleAspectFit
            }
            check.sizeToFit()
            cell.accessoryView = check
        case .skippedOffline:
            let label = UILabel().with {
                $0.text = String(localized: "Skipped Offline")
                $0.font = .preferredFont(forTextStyle: .subheadline)
                $0.textColor = .secondaryLabel
            }
            label.sizeToFit()
            cell.accessoryView = label
        case let .warning(count):
            cell.accessoryView = makeWarningAccessory(count: count)
        }
    }

    private func makeRunningAccessory(detail: String?) -> UIView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        guard let detail, !detail.isEmpty else {
            spinner.sizeToFit()
            return spinner
        }
        let label = UILabel().with {
            let baseSize = UIFont.preferredFont(forTextStyle: .subheadline).pointSize
            $0.text = detail
            $0.font = .monospacedDigitSystemFont(ofSize: baseSize, weight: .regular)
            $0.textColor = .secondaryLabel
        }
        let stack = UIStackView(arrangedSubviews: [label, spinner]).with {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = 8
        }
        let size = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        stack.frame = CGRect(origin: .zero, size: size)
        return stack
    }

    private func makeWarningAccessory(count: Int) -> UIView {
        let icon = UIImageView(
            image: UIImage(systemName: "exclamationmark.circle.fill")?.applyingSymbolConfiguration(.init(pointSize: 16, weight: .semibold)),
        ).with {
            $0.tintColor = .systemOrange
            $0.contentMode = .scaleAspectFit
        }
        guard count > 0 else {
            icon.sizeToFit()
            return icon
        }
        let label = UILabel().with {
            let baseSize = UIFont.preferredFont(forTextStyle: .subheadline).pointSize
            $0.text = "\(count)"
            $0.font = .monospacedDigitSystemFont(ofSize: baseSize, weight: .medium)
            $0.textColor = .systemOrange
        }
        let stack = UIStackView(arrangedSubviews: [label, icon]).with {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = 6
        }
        let size = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        stack.frame = CGRect(origin: .zero, size: size)
        return stack
    }
}
