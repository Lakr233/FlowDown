import AlertController
import ConfigurableKit
import Logger
import SnapKit
import UIKit
import UniformTypeIdentifiers

class EvaluationHistoryController: UIViewController, UITableViewDelegate, UIDocumentPickerDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    private static let reportUTTypeIdentifier = UTType(filenameExtension: "fder")?.identifier ?? "wiki.qaq.fder"
    private static let reportDropTypeIdentifiers: [String] = [
        reportUTTypeIdentifier,
        UTType.json.identifier,
        UTType.propertyList.identifier,
        UTType.fileURL.identifier,
    ]

    var sessions: [EvaluationSession] = []
    private var pendingReloadAnimated: Bool?

    lazy var menuHost = MenuHost.makeEvaluationSessionHost(
        viewController: self,
        screen: .evaluationHistoryRow,
        sessionProvider: { [weak self] id in
            self?.sessions.first(where: { $0.id == id })
        },
        onDidDelete: { [weak self] id in
            guard let self else { return }
            sessions.removeAll { $0.id == id }
            applySnapshot(animated: true)
        },
    )

    lazy var tableView = UITableView(frame: .zero, style: .plain).with {
        $0.backgroundColor = .clear
        $0.separatorInset = .zero
        $0.delegate = self
        $0.dragDelegate = self
        $0.dropDelegate = self
        $0.dragInteractionEnabled = true
        $0.register(HistoryCell.self, forCellReuseIdentifier: "EvaluationHistoryCell")
    }

    private lazy var dataSource = UITableViewDiffableDataSource<Int, UUID>(tableView: tableView) { [weak self] tv, indexPath, id in
        guard let self, let cell = tv.dequeueReusableCell(withIdentifier: "EvaluationHistoryCell", for: indexPath) as? HistoryCell else { return UITableViewCell() }
        if let session = sessions.first(where: { $0.id == id }) {
            cell.load(session: session, modelTitle: EvaluationUI.modelTitle(for: session.modelIdentifier))
            cell.accessibilityCustomActions = menuHost.accessibilityCustomActions(
                for: EvaluationMenuExecutor.sessionSubject(for: session),
                facts: MenuFacts(),
                excludingPrimary: .openEvaluationSession,
            )
        } else {
            cell.prepareForReuse()
        }
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Evaluation History")
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItems = [
            EvaluationUI.barButton(symbol: "trash", title: String(localized: "Delete All"), tintColor: .systemRed, priority: .low, target: self, action: #selector(deleteAllTapped)),
            // A symbol lets the item join a vertical bar, the title labels it in the overflow menu.
            EvaluationUI.barButton(symbol: "square.and.arrow.down", title: String(localized: "Import"), priority: .standard, target: self, action: #selector(importTapped)),
        ]
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        loadData(animated: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadData(animated: false)
    }

    @objc private func importTapped() { EvaluationUI.presentDocumentPicker(utTypeIdentifier: "wiki.qaq.fder", delegate: self, from: self) }

    @objc private func deleteAllTapped() {
        let confirmation = MenuConfirmation(
            title: String(localized: "Delete All Evaluation Sessions"),
            message: String(localized: "Are you sure you want to delete all evaluation sessions?"),
            confirmTitle: String(localized: "Erase All"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        menuHost.presentConfirmation(confirmation) { [weak self] in
            guard let self else { return }
            do {
                try EvaluationSessionManager.shared.deleteAll()
                sessions.removeAll()
                applySnapshot(animated: true)
                Indicator.present(title: "Deleted", referencingView: view)
            } catch {
                Logger.app.errorFile("failed to delete all evaluation sessions: \(error)")
                EvaluationUI.presentOKAlert(title: "Error", message: .init(error.localizedDescription), from: self)
            }
        }
    }

    func loadData(animated: Bool) {
        if menuHost.isShowingContextMenu {
            let shouldSchedule = pendingReloadAnimated == nil
            pendingReloadAnimated = animated
            if shouldSchedule {
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self, let pendingAnimated = pendingReloadAnimated else { return }
                    pendingReloadAnimated = nil
                    loadData(animated: pendingAnimated)
                }
            }
            return
        }
        do {
            sessions = try EvaluationSessionManager.shared.listSessions()
            applySnapshot(animated: animated, reloadItems: true)
        } catch { Logger.app.errorFile("failed to load sessions: \(error)") }
    }

    func applySnapshot(animated: Bool, reloadItems: Bool = false) {
        let validIDs = Set(sessions.map(\.id.uuidString))
        if menuHost.isShowingContextMenu {
            menuHost.dismissContextMenu(in: tableView) { itemID in
                validIDs.contains(itemID.payload)
            }
            let shouldSchedule = pendingReloadAnimated == nil
            pendingReloadAnimated = animated
            if shouldSchedule {
                menuHost.afterContextMenuCloses { [weak self] in
                    guard let self, let pendingAnimated = pendingReloadAnimated else { return }
                    pendingReloadAnimated = nil
                    applySnapshot(animated: pendingAnimated, reloadItems: true)
                }
            }
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        let ids = sessions.map(\.id)
        snapshot.appendItems(ids, toSection: 0)
        if reloadItems { snapshot.reloadItems(ids) }
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    private nonisolated static func decodeSessions(from data: Data) throws -> [EvaluationSession] {
        let json = EvaluationUI.makeISO8601JSONDecoder()
        if let list = try? json.decode([EvaluationSession].self, from: data) { return list }
        if let one = try? json.decode(EvaluationSession.self, from: data) { return [one] }
        let plist = PropertyListDecoder()
        if let list = try? plist.decode([EvaluationSession].self, from: data) { return list }
        return [try plist.decode(EvaluationSession.self, from: data)]
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        EvaluationUI.runImport(title: "Importing", urls: urls, from: self, decode: { data in
            let decoded = try Self.decodeSessions(from: data)
            for session in decoded { _ = try EvaluationSessionManager.shared.save(session) }
            return decoded
        }) { [weak self] _, failures in
            guard let self else { return }
            loadData(animated: true)
            if let first = failures.first {
                EvaluationUI.presentOKAlert(title: "Import Failed", message: .init(first.localizedDescription), from: self)
            } else {
                Indicator.present(title: "Completed", preset: .done, referencingView: view)
            }
        }
    }

    private func indexPath(for itemID: MenuItemID) -> IndexPath? {
        guard let uuid = UUID(uuidString: itemID.payload) else { return nil }
        return dataSource.indexPath(for: uuid)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let session = sessions.first(where: { $0.id == id })
        else { return }
        navigationController?.pushViewController(EvaluationStatusController(session: session), animated: true)
    }

    func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt _: IndexPath) -> UISwipeActionsConfiguration? {
        nil
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let session = sessions.first(where: { $0.id == id })
        else { return nil }
        return menuHost.trailingSwipeActions(
            for: EvaluationMenuExecutor.sessionSubject(for: session),
            facts: MenuFacts(),
        )
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let session = sessions.first(where: { $0.id == id })
        else { return nil }
        return menuHost.contextMenuConfiguration(
            for: EvaluationMenuExecutor.sessionSubject(for: session),
            id: .evaluationSession(id),
            facts: { MenuFacts() },
        )
    }

    func tableView(_ tableView: UITableView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_ tableView: UITableView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_: UITableView, willDisplayContextMenu configuration: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        menuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    func tableView(_: UITableView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        menuHost.contextMenuWillEnd()
    }

    func tableView(_: UITableView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let session = sessions.first(where: { $0.id == id })
        else { return [] }
        let dragItem = MenuHost.fileDragItem(
            typeIdentifier: Self.reportUTTypeIdentifier,
            suggestedName: "\(EvaluationMenuExecutor.exportFileName(for: session)).fder",
            localObject: id,
            encode: {
                guard let data = EvaluationMenuExecutor.encodeSessionData(session) else {
                    throw CocoaError(.coderInvalidValue)
                }
                return data
            },
        )
        return dragItem.map { [$0] } ?? []
    }

    func tableView(_: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath _: IndexPath?) -> UITableViewDropProposal {
        guard session.localDragSession == nil else {
            return MenuHost.tableDropProposal(from: MenuDragDrop.propose(payload: .unsupported, destination: .evaluationHistory))
        }
        let payload: MenuDragPayload = session.hasItemsConforming(toTypeIdentifiers: Self.reportDropTypeIdentifiers)
            ? .evaluationReportFile
            : .unsupported
        return MenuHost.tableDropProposal(from: MenuDragDrop.propose(payload: payload, destination: .evaluationHistory))
    }

    func tableView(_: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard coordinator.session.localDragSession == nil else { return }
        let providers = coordinator.items.map(\.dragItem.itemProvider)
        MenuHost.enqueueDroppedData(
            providers: providers,
            typeIdentifiers: Self.reportDropTypeIdentifiers,
            label: "evaluation report",
            onData: { data in
                let decoded = try Self.decodeSessions(from: data)
                for session in decoded {
                    _ = try EvaluationSessionManager.shared.save(session)
                }
            },
            onComplete: { [weak self] imported, errors in
                guard let self else { return }
                loadData(animated: true)
                if let first = errors.first {
                    EvaluationUI.presentOKAlert(title: "Import Failed", message: .init(first.localizedDescription), from: self)
                } else if imported > 0 {
                    Indicator.present(title: "Completed", preset: .done, referencingView: view)
                }
            },
        )
    }
}

private final class HistoryCell: UITableViewCell {
    private var session: EvaluationSession?
    private lazy var pageView = ConfigurablePageView { [weak self] in self?.session.map { EvaluationStatusController(session: $0) } }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        clipsToBounds = true
        let wrapper = AutoLayoutMarginView(pageView)
        contentView.addSubview(wrapper)
        wrapper.snp.makeConstraints { $0.edges.equalToSuperview() }
        pageView.descriptionLabel.numberOfLines = 1
        pageView.isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        session = nil
        accessibilityCustomActions = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        preservesSuperviewLayoutMargins = false
        separatorInset = .zero
        layoutMargins = .zero
    }

    func load(session: EvaluationSession, modelTitle: String) {
        self.session = session
        pageView.configure(icon: .init(systemName: "chart.bar.xaxis"))
        pageView.configure(title: modelTitle)
        let cases = session.allCases
        let succeeded = cases.count { $0.results.last?.outcome == .pass }
        let failed = cases.count { $0.results.last?.outcome == .fail }
        pageView.configure(description: String(localized: "\(succeeded) succeeded, \(failed) failed, \(cases.count) tests"))
    }
}
