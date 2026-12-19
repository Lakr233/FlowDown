import AlertController
import SnapKit
import UIKit

final class EvaluationStatusController: UIViewController, UICollectionViewDelegate {
    private struct Item: Hashable { let suiteID, caseID: UUID }
    private typealias HeaderText = (title: String, progress: String)
    private typealias SnapshotBuild = (
        snapshot: NSDiffableDataSourceSnapshot<UUID, Item>,
        caseStates: [UUID: (String, EvaluationManifest.Suite.Case.Result.Outcome)],
        headerStates: [UUID: HeaderText],
        changedSections: [UUID],
    )

    let session: EvaluationSession

    private var outcomeFilter: EvaluationManifest.Suite.Case.Result.Outcome?
    private var interactivePopGesturePreviousEnabled: Bool?
    private var lastCaseStates: [UUID: (String, EvaluationManifest.Suite.Case.Result.Outcome)] = [:]
    private var lastHeaderStates: [UUID: HeaderText] = [:]
    private var isApplyingSnapshot = false
    private var pendingApply: SnapshotBuild?
    private var hasPendingSessionUpdate = false

    lazy var caseMenuHost = MenuHost.makeEvaluationCaseHost(
        viewController: self,
        screen: .evaluationCaseCard,
        session: session,
        caseProvider: { [weak self] id in
            guard let self, let uuid = UUID(uuidString: id) else { return nil }
            return session.allCases.first { $0.id == uuid }
        },
        onMutated: { [weak self] _ in
            self?.applySessionUpdate()
        },
    )

    private lazy var shareBarItem = EvaluationUI.barButton(symbol: "square.and.arrow.up", title: String(localized: "Share"), priority: .standard, target: self, action: #selector(shareTapped))
    // The system Back cannot ask before leaving a running evaluation, so this stands in for it.
    private lazy var backBarItem = EvaluationUI.barButton(symbol: "chevron.left", title: String(localized: "Back"), priority: .high, target: self, action: #selector(backTapped))

    lazy var filterBarItem = MenuHost.barButtonItem(
        title: String(localized: "Filter Options"),
        symbol: "line.3.horizontal.decrease",
        accessibilityLabel: String(localized: "Filter Options"),
        priority: .low,
        menuTitle: String(localized: "Filter Options"),
    ) { [weak self] in
        let options: [EvaluationManifest.Suite.Case.Result.Outcome?] = [nil] + EvaluationManifest.Suite.Case.Result.Outcome.displayOrder
        return options.map { option in
            let title = option.map { String(localized: $0.display.titleKey) } ?? String(localized: "All")
            return UIAction(title: title, state: self?.outcomeFilter == option ? .on : .off) { [weak self] _ in
                self?.applyOutcomeFilter(option)
            }
        }
    }

    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: createLayout()).with {
        $0.backgroundColor = .clear
        $0.delegate = self
        $0.register(EvaluationStatusCell.self, forCellWithReuseIdentifier: "EvaluationStatusCell")
        $0.register(EvaluationSuiteHeaderView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "EvaluationSuiteHeaderView")
    }

    private lazy var dataSource: UICollectionViewDiffableDataSource<UUID, Item> = {
        let ds = UICollectionViewDiffableDataSource<UUID, Item>(collectionView: collectionView) { [weak self] cv, indexPath, item in
            guard let self, let cell = cv.dequeueReusableCell(withReuseIdentifier: "EvaluationStatusCell", for: indexPath) as? EvaluationStatusCell else { return UICollectionViewCell() }
            if let caseItem = caseItem(for: item) {
                cell.configure(with: caseItem)
                let subject = EvaluationMenuExecutor.caseSubject(for: caseItem, in: session)
                cell.accessibilityCustomActions = caseMenuHost.accessibilityCustomActions(for: subject, facts: MenuFacts())
            } else {
                cell.accessibilityCustomActions = nil
            }
            return cell
        }
        ds.supplementaryViewProvider = { [weak self] cv, kind, indexPath in
            guard let self, kind == UICollectionView.elementKindSectionHeader,
                  let view = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "EvaluationSuiteHeaderView", for: indexPath) as? EvaluationSuiteHeaderView
            else { return nil }
            let sections = ds.snapshot().sectionIdentifiers
            if sections.indices.contains(indexPath.section), let suite = suite(for: sections[indexPath.section]) {
                view.configure(Self.headerText(for: suite))
            }
            return view
        }
        return ds
    }()

    init(session: EvaluationSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        updateTitle()
        view.backgroundColor = .systemBackground
        setupNavigation()
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide)
            make.left.right.bottom.equalToSuperview()
        }
        applySessionUpdate()
        NotificationCenter.default.addObserver(self, selector: #selector(sessionDidUpdate), name: .evaluationSessionDidUpdate, object: session)
        session.resume()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateInteractivePopGestureState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if let previous = interactivePopGesturePreviousEnabled { navigationController?.interactivePopGestureRecognizer?.isEnabled = previous }
        // A presented sheet marks the navigation controller as being dismissed, not its children.
        guard isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        session.stopAndDispose(save: true)
        navigationController?.isModalInPresentation = false
    }

    func setupNavigation() {
        navigationItem.hidesBackButton = true
        navigationItem.leftBarButtonItem = backBarItem
        navigationItem.rightBarButtonItems = [shareBarItem, filterBarItem]
        updateFilterIcon()
    }

    func applyOutcomeFilter(_ filter: EvaluationManifest.Suite.Case.Result.Outcome?) {
        outcomeFilter = filter
        applySessionUpdate()
        updateFilterIcon()
    }

    func updateFilterIcon() {
        filterBarItem.image = .init(systemName: "line.3.horizontal.decrease")
        filterBarItem.tintColor = outcomeFilter.map { _ in .accent }
    }

    @objc func sessionDidUpdate() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.sessionDidUpdate() }
            return
        }
        applySessionUpdate()
        updateTitle()
        updateInteractivePopGestureState()
    }

    private func updateInteractivePopGestureState() {
        // Swiping the sheet down would skip the exit confirmation and leave the run going.
        navigationController?.isModalInPresentation = session.isRunning
        guard let gesture = navigationController?.interactivePopGestureRecognizer else { return }
        if interactivePopGesturePreviousEnabled == nil { interactivePopGesturePreviousEnabled = gesture.isEnabled }
        gesture.isEnabled = !session.isRunning
    }

    private func exitScreen() {
        if let nav = navigationController, nav.viewControllers.first != self { nav.popViewController(animated: true) } else { dismiss(animated: true) }
    }

    @objc private func backTapped() {
        guard session.isRunning else {
            exitScreen()
            return
        }
        present(AlertViewController(title: "Exit Evaluation", message: "Exiting now will interrupt the running evaluation.") { [weak self] context in
            context.allowSimpleDispose()
            context.addAction(title: "Cancel") { context.dispose() }
            context.addAction(title: "Exit", attribute: .accent) { context.dispose { self?.exitScreen() } }
        }, animated: true)
    }

    @objc private func shareTapped() {
        EvaluationMenuExecutor.exportSession(session, from: self, barItem: shareBarItem)
    }

    private func updateTitle() {
        guard session.isCompleted else {
            title = String(localized: "Running Evaluation")
            return
        }
        let cases = session.allCases
        let resultTitle = String(localized: "Evaluation Result")
        title = "\(resultTitle) - \(cases.count { $0.results.last?.outcome == .pass })/\(cases.count)"
    }

    private func applySessionUpdate() {
        guard isViewLoaded else { return }
        if caseMenuHost.isShowingContextMenu {
            let validIDs = Set(session.allCases.map(\.id.uuidString))
            caseMenuHost.dismissContextMenu(in: collectionView) { itemID in
                validIDs.contains(itemID.payload)
            }
            guard !hasPendingSessionUpdate else { return }
            hasPendingSessionUpdate = true
            caseMenuHost.afterContextMenuCloses { [weak self] in
                guard let self else { return }
                hasPendingSessionUpdate = false
                applySessionUpdate()
            }
            return
        }
        let build = buildSnapshot()
        if isApplyingSnapshot {
            pendingApply = build
            return
        }
        apply(build)
    }

    private func apply(_ build: SnapshotBuild) {
        isApplyingSnapshot = true
        dataSource.apply(build.snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            lastCaseStates = build.caseStates
            lastHeaderStates = build.headerStates
            let changed = Set(build.changedSections)
            if !changed.isEmpty {
                UIView.performWithoutAnimation {
                    for (index, suiteID) in self.dataSource.snapshot().sectionIdentifiers.enumerated() where changed.contains(suiteID) {
                        guard let suite = self.suite(for: suiteID),
                              let view = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: index)) as? EvaluationSuiteHeaderView
                        else { continue }
                        view.configure(Self.headerText(for: suite))
                        view.layoutIfNeeded()
                    }
                }
            }
            isApplyingSnapshot = false
            if let pending = pendingApply {
                pendingApply = nil
                apply(pending)
            }
        }
    }

    private func buildSnapshot() -> SnapshotBuild {
        var snapshot = NSDiffableDataSourceSnapshot<UUID, Item>()
        var newCases: [UUID: (String, EvaluationManifest.Suite.Case.Result.Outcome)] = [:]
        var newHeaders: [UUID: HeaderText] = [:]
        var changedItems: [Item] = []
        var changedSections: [UUID] = []

        for suite in session.manifests.flatMap(\.suites) {
            var items: [Item] = []
            items.reserveCapacity(suite.cases.count)
            for caseItem in suite.cases {
                let outcome = caseItem.results.last?.outcome ?? .notDetermined
                if let filter = outcomeFilter, outcome != filter { continue }
                let state = (caseItem.title, outcome)
                newCases[caseItem.id] = state
                let item = Item(suiteID: suite.id, caseID: caseItem.id)
                if let old = lastCaseStates[caseItem.id], old != state { changedItems.append(item) }
                items.append(item)
            }
            guard !items.isEmpty else { continue }
            let header = Self.headerText(for: suite)
            newHeaders[suite.id] = header
            if let old = lastHeaderStates[suite.id], old != header { changedSections.append(suite.id) }
            snapshot.appendSections([suite.id])
            snapshot.appendItems(items, toSection: suite.id)
        }
        if !changedItems.isEmpty { snapshot.reconfigureItems(changedItems) }
        return (snapshot, newCases, newHeaders, changedSections)
    }

    private static func headerText(for suite: EvaluationManifest.Suite) -> HeaderText {
        let total = suite.cases.count
        let completed = suite.cases.count { $0.results.last.map { $0.outcome != .notDetermined && $0.outcome != .processing } ?? false }
        let progress: String
        if total > 0, completed == total {
            let failed = suite.cases.count { $0.results.last?.outcome == .fail }
            if suite.cases.contains(where: { $0.results.last?.outcome == .awaitingJudging }) { progress = String(localized: "Waiting for evaluation") }
            else if failed > 0 { progress = String(localized: "Completed with \(failed) errors") }
            else { progress = String(localized: "Completed") }
        } else {
            progress = "\(total > 0 ? Int((Double(completed) / Double(total) * 100).rounded()) : 0)%"
        }
        return (String(localized: suite.title), progress)
    }

    private func createLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, environment in
            let available = environment.container.effectiveContentSize.width - 24
            func width(_ cols: Int) -> CGFloat { (available - 10 * CGFloat(max(0, cols - 1))) / CGFloat(cols) }
            var cols = max(1, Int(((available + 10) / 160).rounded(.down)))
            while cols < 20, width(cols) > 250 { cols += 1 }
            while cols > 1, width(cols) < 150 { cols -= 1 }

            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(cols)), heightDimension: .estimated(80)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(80)), repeatingSubitem: item, count: cols)
            group.interItemSpacing = .fixed(10)
            let header = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(30)), elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
            header.pinToVisibleBounds = true
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
            section.interGroupSpacing = 16
            section.boundarySupplementaryItems = [header]
            return section
        }
    }

    private func suite(for suiteID: UUID) -> EvaluationManifest.Suite? { session.manifests.lazy.flatMap(\.suites).first { $0.id == suiteID } }
    private func caseItem(for item: Item) -> EvaluationManifest.Suite.Case? { suite(for: item.suiteID)?.cases.first { $0.id == item.caseID } }

    private func indexPath(for itemID: MenuItemID) -> IndexPath? {
        guard let caseUUID = UUID(uuidString: itemID.payload) else { return nil }
        for item in dataSource.snapshot().itemIdentifiers where item.caseID == caseUUID {
            if let path = dataSource.indexPath(for: item) {
                return path
            }
        }
        return nil
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath), let caseItem = caseItem(for: item) else { return }
        navigationController?.pushViewController(EvaluationCaseDetailController(caseItem: caseItem, session: session), animated: true)
    }

    func collectionView(_: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let item = dataSource.itemIdentifier(for: indexPath), let caseItem = caseItem(for: item) else { return nil }
        return caseMenuHost.contextMenuConfiguration(
            for: EvaluationMenuExecutor.caseSubject(for: caseItem, in: session),
            id: .evaluationCase(caseItem.id.uuidString),
            facts: { MenuFacts() },
        )
    }

    func collectionView(_ collectionView: UICollectionView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: collectionView, cornerRadius: 16) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func collectionView(_ collectionView: UICollectionView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: collectionView, cornerRadius: 16) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func collectionView(_: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        caseMenuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    func collectionView(_: UICollectionView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        caseMenuHost.contextMenuWillEnd()
    }
}

private final class EvaluationStatusCell: UICollectionViewCell {
    private let titleLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .body).bold
        $0.textColor = .label
    }
    private let statusLabel = UILabel().with { $0.font = .preferredFont(forTextStyle: .caption2) }
    private let statusIcon = UIImageView().with { $0.contentMode = .scaleAspectFit }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .gray.withAlphaComponent(0.1)
        contentView.layer.cornerRadius = 16
        contentView.layer.cornerCurve = .continuous
        let topRow = UIStackView(arrangedSubviews: [titleLabel, statusIcon]).with {
            $0.spacing = 8
            $0.alignment = .center
        }
        let stack = UIStackView(arrangedSubviews: [topRow, statusLabel]).with {
            $0.axis = .vertical
            $0.spacing = 8
        }
        contentView.addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalToSuperview().inset(16) }
        statusIcon.snp.makeConstraints { $0.size.equalTo(titleLabel.font.lineHeight).priority(999) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        accessibilityCustomActions = nil
    }

    func configure(with item: EvaluationManifest.Suite.Case) {
        titleLabel.text = item.title
        let display = (item.results.last?.outcome ?? .notDetermined).display
        statusIcon.tintColor = display.color
        statusLabel.textColor = display.color
        statusIcon.image = UIImage(systemName: display.icon)
        statusLabel.text = String(localized: display.titleKey)
    }
}

private final class EvaluationSuiteHeaderView: UICollectionReusableView {
    private let titleLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .headline)
        $0.textColor = .label
    }
    private let progressLabel = AnimatedTextLabel().with {
        $0.font = .preferredFont(forTextStyle: .body)
        $0.textColor = .accent
        $0.textAlignment = .right
        $0.clipsToBounds = true
        $0.setContentHuggingPriority(.required, for: .horizontal)
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
        let row = UIStackView(arrangedSubviews: [titleLabel, progressLabel]).with {
            $0.spacing = 12
            $0.alignment = .center
        }
        [blur, row].forEach(addSubview)
        blur.snp.makeConstraints { make in
            make.top.bottom.equalToSuperview()
            make.left.right.equalToSuperview().inset(-100)
        }
        row.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ text: (title: String, progress: String)) {
        titleLabel.text = text.title
        progressLabel.text = text.progress
    }
}
