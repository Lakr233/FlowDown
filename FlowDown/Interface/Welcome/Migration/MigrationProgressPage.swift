import Combine
import SnapKit
import Storage
import UIKit

final class MigrationProgressPage: UIViewController, UITableViewDelegate {
    nonisolated enum Section: Hashable {
        case steps(MigrationStepGroup.Place)
        case oldData
    }

    nonisolated enum Row: Hashable {
        case step(MigrationStepKind)
        case deleteOldData
    }

    private let flow: MigrationFlow
    private let isReimport: Bool
    private var shownSnapshot: MigrationFlowSnapshot
    private var cancellables: Set<AnyCancellable> = []
    private(set) var currentViewState: MigrationProgressViewState
    private var deletion = OldDataDeletion.unavailable
    /// Asked with every snapshot. Replaced by tests and by the DEBUG preview, like what deletes.
    var canDeleteOldData: (MigrationFlowSnapshot) -> Bool = {
        LegacyDataCleanup.canDelete($0, persisted: .live, hasLegacyDatabase: AppEnvironment.current.legacyDatabase.hasLegacyDatabase)
    }

    var deleteOldData: () async throws -> Void = { try await SettingController.SettingContent.MaintenanceController.deleteLegacyData() }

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
    private(set) lazy var actionBar = WelcomeActionBar(
        title: String(localized: "Updating…"),
        isPrimaryEnabled: false,
        action: {},
    )

    private lazy var dataSource = UITableViewDiffableDataSource<Section, Row>(tableView: tableView) { [weak self] tv, indexPath, row in
        switch row {
        case let .step(kind):
            let cell = tv.dequeueReusableCell(withIdentifier: "step", for: indexPath)
            if let item = self?.currentViewState.steps.first(where: { $0.kind == kind }) { (cell as? MigrationStepCell)?.show(item) }
            return cell
        case .deleteOldData:
            let cell = tv.dequeueReusableCell(withIdentifier: "delete", for: indexPath)
            self?.configureDeletion(cell)
            return cell
        }
    }

    #if DEBUG
        private let previewSnapshot: MigrationFlowSnapshot?
        private var previewDidLoad = {}

        init(flow: MigrationFlow, isReimport: Bool = false, previewSnapshot: MigrationFlowSnapshot? = nil) {
            self.flow = flow
            self.isReimport = isReimport
            self.previewSnapshot = previewSnapshot
            let initial = previewSnapshot ?? DataAreaMigrationCoordinator.shared.uiSnapshot.value
            shownSnapshot = initial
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
            shownSnapshot = initial
            currentViewState = MigrationProgressViewState.make(from: initial)
            super.init(nibName: nil, bundle: nil)
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.hidesBackButton = true
        }
    #endif

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(flow:)") }

    #if DEBUG
        /// Deletes nothing.
        func preview(_ scenario: MigrationFlowPreviewScenario) {
            canDeleteOldData = { _ in scenario.deletion != .unavailable }
            deleteOldData = { try await Task.sleep(for: .seconds(scenario == .deleting ? 3600 : 4)) }
            previewDidLoad = { [weak self] in
                if scenario == .deleting { self?.performDeletion() }
                guard scenario == .counting else { return }
                Task {
                    for count in stride(from: 0, through: 4022, by: 7) {
                        self?.apply(snapshot: MigrationFlowPreviewScenario.reading(count))
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        }
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        // A sheet is a level up, where black turns to gray.
        traitOverrides.userInterfaceLevel = .base
        view.backgroundColor = .systemGroupedBackground
        buildHeaderView()

        tableView.with {
            $0.backgroundColor = .systemGroupedBackground
            $0.delegate = self
            $0.register(MigrationStepCell.self, forCellReuseIdentifier: "step")
            $0.register(UITableViewCell.self, forCellReuseIdentifier: "delete")
            $0.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: "text")
            $0.dataSource = dataSource
            $0.tableHeaderView = headerContainer
        }

        [tableView, actionBar].forEach(view.addSubview)
        tableView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
        // Nothing scrolls below it: it has the color of the page.
        actionBar.blur.isHidden = true

        #if DEBUG
            if let previewSnapshot {
                apply(snapshot: previewSnapshot)
                followDeletion()
                previewDidLoad()
                return
            }
        #endif

        apply(snapshot: DataAreaMigrationCoordinator.shared.uiSnapshot.value)
        DataAreaMigrationCoordinator.shared.uiSnapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.apply(snapshot: snapshot)
            }
            .store(in: &cancellables)
        followDeletion()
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
        noteDeletionShown()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTableHeaderIfNeeded()
    }

    func apply(snapshot: MigrationFlowSnapshot) {
        let isDeletion = deletion == .running || deletion == .done
        // Before the old data is deleted everything in it is moved once more. The page stays on what is finished meanwhile.
        guard !isDeletion || shownSnapshot.progress.phase != .completed else { return }
        shownSnapshot = snapshot
        if !isDeletion { deletion = canDeleteOldData(snapshot) ? .offered : .unavailable }
        showState()
    }

    private func showState() {
        let previous = dataSource.snapshot().numberOfSections == 0 ? nil : currentViewState
        let nextState = MigrationProgressViewState.make(from: shownSnapshot, deletion: deletion)
        guard nextState != previous else { return }
        currentViewState = nextState

        titleLabel.text = nextState.title
        subtitleLabel.text = nextState.subtitle

        var tableSnapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        for group in nextState.groups {
            tableSnapshot.appendSections([.steps(group.place)])
            tableSnapshot.appendItems(group.items.map { .step($0.kind) })
        }
        if nextState.deletion != .unavailable {
            tableSnapshot.appendSections([.oldData])
            tableSnapshot.appendItems([.deleteOldData])
        }
        // Reconfigured, not reloaded, while only the numbers move: the spinner turns on.
        tableSnapshot.reconfigureItems(tableSnapshot.itemIdentifiers)
        let withNewFooter = nextState.groups.filter { group in
            previous?.groups.contains { $0.place == group.place && $0.footer != group.footer } ?? false
        }
        tableSnapshot.reloadSections(withNewFooter.map { .steps($0.place) })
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
            flow.performTryAgain(isReimport: isReimport || shownSnapshot.isReimportMode)
        }
    }

    private func buildHeaderView() {
        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).with {
            $0.axis = .vertical
            $0.alignment = .fill
            $0.spacing = 12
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

    // MARK: Table

    func tableView(_: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard case let .steps(place)? = dataSource.sectionIdentifier(for: section) else { return nil }
        return makeText(place.localizedTitle, style: .groupedHeader(), font: .subheadline)
    }

    func tableView(_: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        // It has no title, only the space above it.
        dataSource.sectionIdentifier(for: section) == .oldData ? 6 : UITableView.automaticDimension
    }

    func tableView(_: UITableView, viewForFooterInSection section: Int) -> UIView? {
        guard case let .steps(place)? = dataSource.sectionIdentifier(for: section),
              let footer = currentViewState.groups.first(where: { $0.place == place })?.footer
        else { return nil }
        return makeText(footer, style: .groupedFooter(), font: .footnote, bottom: 16)
    }

    private func makeText(_ text: String, style: UIListContentConfiguration, font: UIFont.TextStyle, bottom: CGFloat? = nil) -> UIView? {
        var content = style
        content.text = text
        content.textProperties.font = .preferredFont(forTextStyle: font)
        content.textProperties.color = .secondaryLabel
        content.textProperties.transform = .none
        content.directionalLayoutMargins.leading = MigrationStepCell.inset
        content.directionalLayoutMargins.trailing = MigrationStepCell.inset
        if let bottom { content.directionalLayoutMargins.bottom = bottom }
        content.axesPreservingSuperviewLayoutMargins = []
        let view = tableView.dequeueReusableHeaderFooterView(withIdentifier: "text")
        view?.contentConfiguration = content
        return view
    }

    func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        canSelect(indexPath)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard canSelect(indexPath) else { return }
        SettingController.SettingContent.MaintenanceController.presentDeleteLegacyDataConfirmation(from: self) { [weak self] in
            self?.performDeletion()
        }
    }

    private func canSelect(_ indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) == .deleteOldData && deletion == .offered
    }

    private func configureDeletion(_ cell: UITableViewCell) {
        var content = UIListContentConfiguration.subtitleCell()
        content.directionalLayoutMargins = .init(top: 16, leading: MigrationStepCell.inset, bottom: 16, trailing: MigrationStepCell.inset)
        content.axesPreservingSuperviewLayoutMargins = []
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        cell.accessoryView = nil
        cell.accessibilityTraits = []
        switch currentViewState.deletion {
        case .unavailable, .offered:
            content.text = String(localized: "Delete Old Data…")
            content.textProperties.color = .systemRed
            content.secondaryText = String(localized: "Data the earlier version of FlowDown left on this device and in iCloud. Keeping it does no harm, and you can delete it later in Maintenance.")
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            content.secondaryTextProperties.color = .secondaryLabel
            content.textToSecondaryTextVerticalPadding = 6
            cell.accessibilityTraits = .button
        case .running:
            content.text = String(localized: "Deleting…")
            content.textProperties.color = .secondaryLabel
            cell.accessoryView = UIActivityIndicatorView(style: .medium).with { $0.startAnimating() }
        case .done:
            content.text = String(localized: "Deleted")
            cell.accessoryView = MigrationStepCell.makeCheckmark()
        }
        cell.contentConfiguration = content
    }

    // MARK: Delete Old Data

    @discardableResult
    func performDeletion() -> Task<Void, Never>? {
        guard deletion == .offered else { return nil }
        return OldDataDeletionRun.shared.start(deleteOldData)
    }

    /// Also one that began on a page closed by now.
    private func followDeletion() {
        OldDataDeletionRun.shared.phase
            .sink { [weak self] phase in self?.show(phase) }
            .store(in: &cancellables)
    }

    private func show(_ phase: OldDataDeletionRun.Phase) {
        switch phase {
        case .none: return
        case .running, .done:
            deletion = if case .running = phase { .running } else { .done }
            showState()
        case .failed:
            deletion = .unavailable
            apply(snapshot: liveSnapshot)
        }
        DispatchQueue.main.async { [weak self] in self?.noteDeletionShown() }
    }

    /// What came of it is there once, for a page the person sees.
    private func noteDeletionShown() {
        guard viewIfLoaded?.window != nil else { return }
        let phase = OldDataDeletionRun.shared.phase
        switch phase.value {
        case .none, .running: break
        case .done: phase.send(.none)
        case let .failed(error):
            phase.send(.none)
            Indicator.present(error, on: self)
        }
    }

    private var liveSnapshot: MigrationFlowSnapshot {
        #if DEBUG
            if let previewSnapshot { return previewSnapshot }
        #endif
        return DataAreaMigrationCoordinator.shared.uiSnapshot.value
    }
}

/// One row of the page: its name and how far it is, with a bar below while the total is known.
final class MigrationStepCell: UITableViewCell {
    static let inset: CGFloat = 18

    let nameLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.numberOfLines = 0
    }
    let detailLabel = UILabel().with {
        $0.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedDigitSystemFont(ofSize: 15, weight: .regular))
        $0.adjustsFontForContentSizeCategory = true
        $0.adjustsFontSizeToFitWidth = true
        $0.minimumScaleFactor = 0.6
    }
    let bar = UIProgressView(progressViewStyle: .default).with {
        $0.tintColor = .accent
        $0.trackTintColor = .tertiarySystemFill
        $0.layer.cornerRadius = 3
        $0.clipsToBounds = true
    }
    let spinner = UIActivityIndicatorView(style: .medium)
    let icon = MigrationStepCell.makeCheckmark()
    private let line = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        separatorInset = UIEdgeInsets(top: 0, left: Self.inset, bottom: 0, right: Self.inset)
        isAccessibilityElement = true

        for view in [detailLabel, spinner, icon] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(view === detailLabel ? .init(751) : .required, for: .horizontal)
        }
        let trailing = UIStackView(arrangedSubviews: [detailLabel, spinner, icon]).with {
            $0.alignment = .center
            $0.spacing = 10
        }
        [nameLabel, trailing].forEach(line.addArrangedSubview)
        line.spacing = 10
        let stack = UIStackView(arrangedSubviews: [line, bar]).with {
            $0.axis = .vertical
            $0.spacing = 12
        }
        contentView.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.top.bottom.equalToSuperview().inset(16).priority(999)
            make.leading.trailing.equalToSuperview().inset(Self.inset)
        }
        line.snp.makeConstraints { $0.height.greaterThanOrEqualTo(22) }
        bar.snp.makeConstraints { $0.height.equalTo(6) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    static func makeCheckmark() -> UIImageView {
        UIImageView(
            image: UIImage(systemName: "checkmark")?.applyingSymbolConfiguration(.init(pointSize: 15, weight: .semibold)),
        ).with { $0.tintColor = .accent }
    }

    func show(_ item: MigrationStepItem) {
        let isLarge = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        line.axis = isLarge ? .vertical : .horizontal
        line.alignment = isLarge ? .leading : .center
        nameLabel.text = item.kind.localizedTitle
        nameLabel.textColor = item.status == .pending ? .tertiaryLabel : .label
        detailLabel.textColor = .secondaryLabel
        var isSpinning = false
        var symbol: String?
        switch item.status {
        case .pending:
            detailLabel.text = String(localized: "Waiting")
        case let .running(detail):
            detailLabel.text = detail
            isSpinning = item.fraction == nil
        case .completed:
            detailLabel.text = item.result
            symbol = "checkmark"
        case .skippedOffline:
            detailLabel.text = String(localized: "Skipped Offline")
        case let .warning(count):
            detailLabel.text = item.result ?? (count > 0 ? "\(count)" : nil)
            detailLabel.textColor = .systemOrange
            symbol = "exclamationmark.circle.fill"
        }
        detailLabel.isHidden = detailLabel.text == nil

        spinner.isHidden = !isSpinning
        if isSpinning { spinner.startAnimating() } else { spinner.stopAnimating() }
        icon.isHidden = symbol == nil
        if let symbol {
            icon.image = UIImage(systemName: symbol)?.applyingSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
            icon.tintColor = item.status == .completed ? .accent : .systemOrange
        }

        let isMoving = !bar.isHidden && item.fraction != nil && window != nil && !UIAccessibility.isReduceMotionEnabled
        bar.isHidden = item.fraction == nil
        bar.setProgress(Float(item.fraction ?? 0), animated: isMoving)

        accessibilityLabel = nameLabel.text
        accessibilityValue = [detailLabel.text, item.status == .completed ? String(localized: "Done") : nil]
            .compactMap(\.self).joined(separator: ", ")
    }
}
