import Combine
import SnapKit
import Storage
import UIKit

final class MigrationProgressPage: StepsPage, UITableViewDelegate {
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

    private lazy var dataSource = UITableViewDiffableDataSource<Section, Row>(tableView: tableView) { [weak self] tv, indexPath, row in
        switch row {
        case let .step(kind):
            let cell = tv.dequeueReusableCell(withIdentifier: "step", for: indexPath)
            if let item = self?.currentViewState.steps.first(where: { $0.kind == kind }) { (cell as? MigrationStepCell)?.show(item) }
            return cell
        case .deleteOldData:
            let cell = tv.dequeueReusableCell(withIdentifier: "delete", for: indexPath)
            if let deletion = self?.currentViewState.deletion { (cell as? MigrationStepCell)?.show(deletion) }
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
            super.init()
        }
    #else
        init(flow: MigrationFlow, isReimport: Bool = false) {
            self.flow = flow
            self.isReimport = isReimport
            let initial = DataAreaMigrationCoordinator.shared.uiSnapshot.value
            shownSnapshot = initial
            currentViewState = MigrationProgressViewState.make(from: initial)
            super.init()
        }
    #endif

    #if DEBUG
        /// Deletes nothing.
        func preview(_ scenario: MigrationFlowPreviewScenario) {
            canDeleteOldData = { _ in scenario.deletion != .unavailable }
            deleteOldData = {
                if scenario != .deleting { try await Task.sleep(for: .seconds(scenario == .checking ? 3600 : 2)) }
                OldDataDeletionRun.shared.progress.value.step = .device
                try await Task.sleep(for: .seconds(scenario == .deleting ? 3600 : 2))
            }
            previewDidLoad = { [weak self] in
                if scenario.deletion.isUnderWay { self?.performDeletion() }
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
        tableView.with {
            $0.delegate = self
            $0.register(MigrationStepCell.self, forCellReuseIdentifier: "delete")
            $0.dataSource = dataSource
        }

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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        noteDeletionShown()
    }

    func apply(snapshot: MigrationFlowSnapshot) {
        let isDeletion = deletion.isUnderWay || deletion == .done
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
        if let previous, previous.deletion != .unavailable, nextState.deletion != .unavailable, previous.deletion != nextState.deletion {
            tableSnapshot.reloadSections([.oldData])
        }
        dataSource.apply(tableSnapshot, animatingDifferences: false)

        show(title: nextState.title, subtitle: nextState.subtitle, actionBar: nextState.actionBar)
    }

    override func handleAction(_ action: MigrationBarAction) {
        switch action {
        case .none, .migrateData:
            break
        case .continueInBackground:
            flow.dismiss()
        case .dismissLater:
            flow.putOff()
        case .getStarted:
            flow.finish()
        case .retryFailedItems:
            flow.performRetryFailedItems()
        case .tryAgain:
            flow.performTryAgain(isReimport: isReimport || shownSnapshot.isReimportMode)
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
        let footer: String? = switch dataSource.sectionIdentifier(for: section) {
        case let .steps(place): currentViewState.groups.first { $0.place == place }?.footer
        // About a choice that is there no more once it was made.
        case .oldData where currentViewState.deletion == .offered:
            String(localized: "Data the earlier version of FlowDown left on this device and in iCloud. Keeping it does no harm, and you can delete it later in Maintenance.")
        case .oldData, nil: nil
        }
        guard let footer else { return nil }
        return makeText(footer, style: .groupedFooter(), font: .footnote, bottom: 16)
    }

    func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        canSelect(indexPath)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard canSelect(indexPath) else { return }
        SettingController.SettingContent.MaintenanceController.presentDeleteLegacyDataConfirmation(from: self) { [weak self] asked in
            self?.performDeletion(asked: asked)
        }
    }

    private func canSelect(_ indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) == .deleteOldData && deletion == .offered
    }

    // MARK: Delete Old Data

    @discardableResult
    func performDeletion(asked: OldDataDeletionRun.Asked = .init()) -> Task<Void, Never>? {
        guard deletion == .offered else { return nil }
        return OldDataDeletionRun.shared.start(asked: asked, deleteOldData)
    }

    /// Also one that began on a page closed by now.
    private func followDeletion() {
        OldDataDeletionRun.shared.phase
            .combineLatest(OldDataDeletionRun.shared.progress.map(\.step).removeDuplicates())
            .sink { [weak self] phase, step in self?.show(phase, step) }
            .store(in: &cancellables)
    }

    private func show(_ phase: OldDataDeletionRun.Phase, _ step: OldDataDeletionRun.Progress.Step) {
        guard !OldDataDeletionRun.shared.hasOwnPage else { return }
        switch phase {
        case .none: return
        case .running:
            deletion = step == .checking ? .checking : .running
            showState()
        case .done:
            deletion = .done
            showState()
        case .failed:
            deletion = .unavailable
            apply(snapshot: liveSnapshot)
        }
        DispatchQueue.main.async { [weak self] in self?.noteDeletionShown() }
    }

    /// What went wrong is said once, on a page the person sees.
    private func noteDeletionShown() {
        let phase = OldDataDeletionRun.shared.phase
        guard !OldDataDeletionRun.shared.hasOwnPage, viewIfLoaded?.window != nil, case let .failed(error) = phase.value else { return }
        phase.send(.none)
        Indicator.present(error, on: self)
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
    let bar = CapsuleProgressBar(color: .accent)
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

    /// The row of the old data. What stands at its end is in line with the rows above it.
    func show(_ deletion: OldDataDeletion) {
        switch deletion {
        case .unavailable, .offered:
            nameLabel.text = String(localized: "Delete Old Data…")
            nameLabel.textColor = .systemRed
        case .checking, .running:
            nameLabel.text = deletion == .checking ? String(localized: "Checking…") : String(localized: "Deleting…")
            nameLabel.textColor = .secondaryLabel
            spinner.startAnimating()
        case .done:
            nameLabel.text = String(localized: "Deleted")
            nameLabel.textColor = .label
        }
        spinner.isHidden = !deletion.isUnderWay
        icon.isHidden = deletion != .done
        for view in [detailLabel, bar] { view.isHidden = true }
        selectionStyle = deletion == .offered ? .default : .none
        accessibilityLabel = nameLabel.text
        accessibilityTraits = deletion == .offered ? .button : []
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
            detailLabel.text = item.result ?? String(localized: "Waiting")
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

        // The share before the bar is shown: one that appears has nowhere to slide from.
        bar.fraction = item.fraction
        bar.isHidden = item.fraction == nil

        accessibilityLabel = nameLabel.text
        accessibilityValue = [detailLabel.text, item.status == .completed ? String(localized: "Done") : nil]
            .compactMap(\.self).joined(separator: ", ")
    }
}
