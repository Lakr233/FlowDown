import Combine
import UIKit

/// What is deleted on a page of its own.
enum DeletionKind: Equatable {
    /// "Erase All Data".
    case everything
    /// "Delete Old Data", without a migration page.
    case oldData
    /// "Reset and Delete iCloud Data".
    case reset

    /// How far it is. Nil once there is nothing to tell any more. On the main thread.
    @MainActor
    var viewState: AnyPublisher<DeletionViewState?, Never> {
        switch self {
        case .everything:
            DataEraser.shared.progress
                .map { $0.map { DeletionViewState.make($0, isOldDataInICloud: DataEraser.shared.isOldDataInICloud) } }
                .eraseToAnyPublisher()
        case .oldData:
            OldDataDeletionRun.shared.phase
                .combineLatest(OldDataDeletionRun.shared.progress, DeletionViewState.makeOldData)
                .eraseToAnyPublisher()
        case .reset:
            ICloudResetRun.shared.phase.map(DeletionViewState.makeReset).eraseToAnyPublisher()
        }
    }

    @MainActor
    func tryAgain() {
        switch self {
        case .everything:
            Task {
                do { try await DataEraser.shared.retry() } catch { Logger.app.errorFile("[Erase] not everything was erased: \(error.logCode)") }
            }
        case .oldData:
            OldDataDeletionRun.shared.startAgain()
        case .reset:
            ICloudResetRun.shared.tryAgain()
        }
    }

    /// The page is closed without trying again.
    @MainActor
    func leave() {
        switch self {
        case .everything: DataEraser.shared.forgetKeptOldDatabase()
        case .oldData: break
        case .reset: ICloudResetRun.shared.forgetClosed()
        }
    }

    /// The finishing button of the page.
    @MainActor
    func endFinished() {
        switch self {
        case .everything: DataEraser.shared.forgetFinished()
        case .oldData: OldDataDeletionRun.shared.endFinished()
        // The app is closed.
        case .reset: break
        }
    }
}

/// Everything `DeletionPage` shows.
struct DeletionViewState: Equatable {
    let title: String
    let subtitle: String
    let rows: [MigrationStepItem]
    /// Below the last row.
    var footer: String?
    let actionBar: MigrationActionBarState

    static func make(_ progress: DataEraser.Progress, isOldDataInICloud: Bool = false) -> DeletionViewState {
        var models = MigrationStepItem(kind: .smallFiles, status: .completed, result: String(localized: "Deleted"))
        var conversations = MigrationStepItem(kind: .conversations, status: .pending)
        var title = String(localized: "Deleting Your Data")
        var subtitle = progress.isSynced
            ? String(localized: "Conversations, models, and other data are being deleted from this device, iCloud, and your other devices. Your settings are kept.")
            : String(localized: "Conversations, models, and other data on this device are being deleted. Your settings are kept.")
        var footer: String?
        let actionBar: MigrationActionBarState
        let allConversations = MigrationStepItem(
            kind: .conversations, status: .completed,
            result: progress.total > 0
                ? String(format: String(localized: "Conversation Count (Migration Page)", defaultValue: "%lld"), progress.total)
                : String(localized: "Deleted"),
        )
        switch progress.step {
        case .models:
            models = MigrationStepItem(kind: .smallFiles, status: .running(detail: nil))
            actionBar = .deleting
        case .conversations:
            conversations = progress.total > 0
                ? MigrationStepItem(
                    kind: .conversations, status: .running(detail: "\(progress.erased) / \(progress.total)"),
                    fraction: Double(progress.erased) / Double(progress.total),
                )
                : MigrationStepItem(kind: .conversations, status: .running(detail: nil))
            footer = String(localized: "You can leave this page while the deletion continues. New conversations you start now won't be deleted.")
            actionBar = .deletingInBackground
        case .finished:
            title = String(localized: "All Deleted")
            subtitle = String(localized: "Your conversations, models, and other data were deleted. Your settings were kept.")
            conversations = allConversations
            if isOldDataInICloud {
                footer = String(localized: "The data an earlier version of FlowDown kept in iCloud is still there. To delete it, use Delete Old Data in Maintenance.")
            }
            actionBar = .deletionFinished
        case let .failed(left):
            title = String(localized: "Deletion Not Finished")
            if let left, left > 0 {
                conversations = MigrationStepItem(
                    kind: .conversations, status: .warning(count: left), result: "\(progress.erased) / \(progress.total)",
                )
                subtitle = left == 1
                    ? String(localized: "1 conversation was not deleted. You can try again now.")
                    : String(format: String(localized: "%lld conversations were not deleted. You can try again now."), left)
            } else {
                if left == 0 { conversations = allConversations }
                models = MigrationStepItem(kind: .smallFiles, status: .warning(count: 0))
                subtitle = String(localized: "Some data was not deleted. You can try again now.")
            }
            actionBar = .deletionFailed
        }
        return DeletionViewState(title: title, subtitle: subtitle, rows: [models, conversations], footer: footer, actionBar: actionBar)
    }

    static func makeOldData(_ phase: OldDataDeletionRun.Phase, _ progress: OldDataDeletionRun.Progress) -> DeletionViewState? {
        let itemsRead = MigrationProgressViewState.itemsRead(progress.itemsRead)
        var check: MigrationStepItem? = progress.isHistoryErased ? nil : MigrationStepItem(kind: .check, status: .completed, result: itemsRead)
        let kinds: [MigrationStepKind] = progress.isOnlyOnDevice ? [.device] : progress.isOnlyInICloud ? [.previousCloud] : [.device, .previousCloud]
        let failure: (any Error)?
        switch phase {
        case .none:
            return nil
        case .done:
            return DeletionViewState(
                title: String(localized: "Old Data Deleted"), subtitle: String(localized: "Your data in this version is not affected."),
                rows: [check].compactMap(\.self) + steps(kinds, done: kinds.count), actionBar: .deletionFinished,
            )
        case .running:
            failure = nil
        case let .failed(error):
            failure = error
        }
        var title = String(localized: "Deleting Old Data")
        var subtitle = progress.isOnlyInICloud
            ? String(localized: "Your data in this version is not affected.")
            : String(localized: "The data an earlier version of FlowDown kept on this device and in iCloud is being deleted. Your data in this version is not affected.")
        let done: Int?
        switch progress.step {
        case .checking where progress.isHistoryErased: done = failure == nil ? 0 : nil
        case .checking:
            title = String(localized: "Checking Old Data")
            subtitle = String(localized: "Before anything is deleted, the old data is read once more to make sure everything in it has been moved.")
            check = MigrationStepItem(kind: .check, status: failure == nil ? .running(detail: itemsRead) : .warning(count: 0))
            done = nil
        case .device: done = 0
        case .cloud: done = kinds.count - 1
        }
        var actionBar = MigrationActionBarState.deletingInBackground
        if let failure {
            title = done == nil ? String(localized: "Check Not Finished") : String(localized: "Deletion Not Finished")
            subtitle = failure.localizedDescription
            // Trying again would find the same.
            actionBar = failure as? LegacyDataCleanupError == .migrationNotFinished ? .migrationNeeded : .deletionFailed
        }
        return DeletionViewState(
            title: title, subtitle: subtitle,
            rows: [check].compactMap(\.self) + steps(kinds, done: done, isFailed: failure != nil), actionBar: actionBar,
        )
    }

    static func makeReset(_ phase: ICloudResetRun.Phase) -> DeletionViewState? {
        let failure: (any Error)?, done: Int
        switch phase {
        case .none: return nil
        case .iCloud: (failure, done) = (nil, 0)
        case .device: (failure, done) = (nil, 1)
        case let .failed(error): (failure, done) = (error, 0)
        case let .closed(isICloudDeleted):
            return DeletionViewState(
                title: String(localized: "Reset Not Finished"),
                subtitle: isICloudDeleted
                    ? String(localized: "The app was closed before the reset was finished. The data in iCloud was deleted, but data may still be on this device.")
                    : String(localized: "The app was closed before the reset was finished. Data may still be in iCloud, and the data on this device was not deleted."),
                rows: steps([.iCloudData, .deviceData], done: isICloudDeleted ? 1 : 0, isFailed: true), actionBar: .deletionFailed,
            )
        }
        return DeletionViewState(
            title: failure == nil ? String(localized: "Resetting") : String(localized: "Deletion Not Finished"),
            subtitle: failure == nil
                ? String(localized: "The data in iCloud and on this device is being deleted, and settings return to their defaults. The app will close afterward.")
                : (failure as? DataMaintenanceError)?.errorDescription ?? String(localized: "Some data was not deleted. You can try again now."),
            rows: steps([.iCloudData, .deviceData], done: done, isFailed: failure != nil),
            actionBar: failure == nil ? .deleting : .deletionFailed,
        )
    }

    /// One after the other, and nobody knows how long either takes. `done` is nil before the first one.
    private static func steps(_ kinds: [MigrationStepKind], done: Int?, isFailed: Bool = false) -> [MigrationStepItem] {
        kinds.enumerated().map { index, kind in
            if let done, index < done { return MigrationStepItem(kind: kind, status: .completed, result: String(localized: "Deleted")) }
            guard index == done else { return MigrationStepItem(kind: kind, status: .pending) }
            return MigrationStepItem(kind: kind, status: isFailed ? .warning(count: 0) : .running(detail: nil))
        }
    }
}

extension MigrationActionBarState {
    /// Nothing else can be done meanwhile.
    static var deleting: Self {
        Self(primaryTitle: String(localized: "Deleting…"), isPrimaryEnabled: false, primaryAction: .none, secondaryTitle: nil, secondaryAction: .none)
    }

    static var deletingInBackground: Self {
        Self(
            primaryTitle: String(localized: "Continue in Background"), isPrimaryEnabled: true, primaryAction: .continueInBackground,
            secondaryTitle: nil, secondaryAction: .none,
        )
    }

    static var deletionFinished: Self {
        Self(primaryTitle: String(localized: "Done"), isPrimaryEnabled: true, primaryAction: .getStarted, secondaryTitle: nil, secondaryAction: .none)
    }

    static var deletionFailed: Self {
        Self(
            primaryTitle: String(localized: "Try Again"), isPrimaryEnabled: true, primaryAction: .tryAgain,
            secondaryTitle: String(localized: "Later"), secondaryAction: .dismissLater,
        )
    }

    static var migrationNeeded: Self {
        Self(
            primaryTitle: String(localized: "Migrate Data"), isPrimaryEnabled: true, primaryAction: .migrateData,
            secondaryTitle: String(localized: "Later"), secondaryAction: .dismissLater,
        )
    }
}

/// Shows how far a deletion is. The deletion does not need the page, and goes on without it.
final class DeletionPage: StepsPage, UITableViewDelegate {
    private let flow: MigrationFlow
    private let kind: DeletionKind
    private(set) var viewState: DeletionViewState?
    private var isOver = false
    private var hasAppeared = false
    private var cancellables: Set<AnyCancellable> = []

    private lazy var dataSource = UITableViewDiffableDataSource<Int, MigrationStepKind>(tableView: tableView) { [weak self] tableView, indexPath, row in
        let cell = tableView.dequeueReusableCell(withIdentifier: "step", for: indexPath)
        if let item = self?.viewState?.rows.first(where: { $0.kind == row }) { (cell as? MigrationStepCell)?.show(item) }
        return cell
    }

    init(flow: MigrationFlow, kind: DeletionKind) {
        self.flow = flow
        self.kind = kind
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.delegate = self
        tableView.dataSource = dataSource
        #if DEBUG
            if let preview = DeletionPreview.current { return show(preview.viewState) }
        #endif
        kind.viewState
            .sink { [weak self] state in self?.show(state) }
            .store(in: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        if isOver { flow.dismiss() }
    }

    private func show(_ state: DeletionViewState?) {
        guard let state else {
            isOver = true
            if hasAppeared { flow.dismiss() }
            return
        }
        guard state != viewState else { return }
        let hasSameFooter = state.footer == viewState?.footer
        viewState = state
        show(title: state.title, subtitle: state.subtitle, actionBar: state.actionBar)

        var rows = NSDiffableDataSourceSnapshot<Int, MigrationStepKind>()
        rows.appendSections([0])
        rows.appendItems(state.rows.map(\.kind))
        // Reconfigured, not reloaded, while only the numbers move: the bar slides, the spinner turns on.
        if hasSameFooter { rows.reconfigureItems(rows.itemIdentifiers) } else { rows.reloadSections([0]) }
        dataSource.apply(rows, animatingDifferences: false)
    }

    override func handleAction(_ action: MigrationBarAction) {
        switch action {
        case .none, .retryFailedItems:
            break
        case .continueInBackground, .dismissLater:
            flow.dismiss()
            kind.leave()
        case .getStarted:
            // First the page: it closes by itself when there is nothing to tell.
            flow.dismiss()
            kind.endFinished()
        case .tryAgain where kind == .oldData && OldDataDeletionRun.shared.asksAgain:
            SettingController.SettingContent.MaintenanceController.presentDeleteLegacyDataConfirmation(from: self) {
                OldDataDeletionRun.shared.startAgain(asked: $0)
            }
        case .tryAgain:
            kind.tryAgain()
        case .migrateData:
            flow.migrateInstead()
        }
    }

    // MARK: Table

    func tableView(_: UITableView, viewForFooterInSection _: Int) -> UIView? {
        viewState?.footer.flatMap { makeText($0, style: .groupedFooter(), font: .footnote, bottom: 16) }
    }

    func tableView(_: UITableView, shouldHighlightRowAt _: IndexPath) -> Bool { false }
}

#if DEBUG
    /// Debug-only fixed states for simulator screenshots: launch with `FLOWDOWN_DELETION_PREVIEW=<case>`. Deletes nothing.
    enum DeletionPreview: String {
        static let environmentKey = "FLOWDOWN_DELETION_PREVIEW"

        case models
        case conversations
        case finished
        case failed
        case oldDataCheck = "old-data-check"
        case oldDataCheckFailed = "old-data-check-failed"
        case oldDataNotMoved = "old-data-not-moved"
        case oldData = "old-data"
        case oldDataFinished = "old-data-finished"
        case oldDataFailed = "old-data-failed"
        case reset
        case resetFailed = "reset-failed"
        case resetClosed = "reset-closed"
        case resetClosedOnDevice = "reset-closed-on-device"

        static var current: DeletionPreview? {
            ProcessInfo.processInfo.environment[environmentKey].flatMap(DeletionPreview.init)
        }

        var viewState: DeletionViewState? {
            switch self {
            case .models: .make(.init(isSynced: true))
            case .conversations: .make(.init(step: .conversations, erased: 137, total: 370, isSynced: true))
            case .finished: .make(.init(step: .finished, erased: 370, total: 370, isSynced: true))
            case .failed: .make(.init(step: .failed(left: 3), erased: 367, total: 370, isSynced: true))
            case .oldDataCheck: .makeOldData(.running, .init(itemsRead: 3335))
            case .oldDataCheckFailed: .makeOldData(.failed(LegacyDataCleanupError.oldICloudNotRead), .init(itemsRead: 3335))
            case .oldDataNotMoved: .makeOldData(.failed(LegacyDataCleanupError.migrationNotFinished), .init(itemsRead: 4022))
            case .oldData: .makeOldData(.running, .init(step: .cloud, itemsRead: 4022))
            case .oldDataFinished: .makeOldData(.done, .init(step: .cloud, itemsRead: 4022))
            case .oldDataFailed: .makeOldData(.failed(LegacyDataCleanupError.cloudDeleteFailed), .init(step: .cloud, itemsRead: 4022))
            case .reset: .makeReset(.iCloud)
            case .resetFailed: .makeReset(.failed(DataMaintenanceError.iCloudUnavailable))
            case .resetClosed: .makeReset(.closed(isICloudDeleted: false))
            case .resetClosedOnDevice: .makeReset(.closed(isICloudDeleted: true))
            }
        }
    }
#endif
